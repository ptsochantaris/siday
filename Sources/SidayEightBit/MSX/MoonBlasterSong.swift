// Copyright (C) 2026 Paul Tsochantaris
// SPDX-License-Identifier: GPL-2.0-or-later

import SidayFoundation

// MoonBlaster 1.4 (Moonsoft, 1992 and 1993), the tracker of the Dutch MSX scene, for the MSX's two FM
// add-ons: MSX-MUSIC, the YM2413 of Panasonic's FM-PAC, and MSX-AUDIO, the Y8950 of Panasonic's FS-CA1
// and Philips' Music Module, with its samples. A song, saved for playing ("user mode"), is an .MBM
// file: a header of its instruments and settings, the order its patterns are played in, and the
// patterns; its samples are in a kit, an .MBK file, which the song names.
//
// What follows was read from Moonsoft's own replayer, the "MoonBlaster BASIC driver v1.4", by its
// workings, with BiFi's Master System port of Remco Schrijvers' source (MBMPlay-SMS) as the map; and
// checked against it as libkss runs it, write for write.

/// A MoonBlaster song, read.
struct MoonBlasterSong {
    /// The file, and as much again of noughts after it, as the MSX's memory had after it: a damaged
    /// song may read past its end, and the replayer reads what is there.
    let data: [UInt8]
    /// How long the file is.
    let size: Int
    /// The last of its positions: there are one more than this.
    var last: Int { Int(data[0x000]) }
    /// Where its order of patterns is, and its table of where each pattern is.
    let positions: Int, patterns: Int

    /// Its name, of forty letters. (The byte after them is not of it: it is nought, one or two, and
    /// what it is for is not known; the replayer does not read it.)
    var title: String {
        var bytes = Array(data[0x0CF ..< 0x0F7].prefix { $0 != 0 })
        while bytes.last == 0x20 { bytes.removeLast() }
        while bytes.first == 0x20 { bytes.removeFirst() }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The name of the kit of samples it plays, as a file's name without its ending: what the
    /// MoonBlaster loader looked for, `NAME.MBK`.
    var kitName: String {
        String(decoding: data[0x140 ..< 0x148].prefix { $0 != 0x20 && $0 != 0 }, as: UTF8.self)
    }

    /// The chip each of its nine channels plays on, and the column of its samples and drums: bit 0
    /// the MSX-AUDIO, bit 1 the MSX-MUSIC.
    var chipSet: [UInt8] { Array(data[0x0C3 ..< 0x0CD]) }
    /// True if the MSX-MUSIC's last three channels are its five drums.
    var drums: Bool { data[0x0CE] & 0x20 != 0 }

    init(_ file: [UInt8]) throws(TuneError) {
        guard file.count >= 0x179 else { throw .malformed("an MBM file too short to be a MoonBlaster song") }
        // (A song saved in the editor's own way, "edit mode", is played as it would have been saved for
        // playing.)
        let data = file[0] == 0xFF ? try Self.userMode(fromEditMode: file) : file
        self.data = data + [UInt8](repeating: 0, count: data.count + 0x10000)
        size = data.count
        positions = 0x178
        patterns = 0x178 + Int(data[0]) + 1
        guard patterns + 2 <= data.count else { throw .malformed("a MoonBlaster song whose order of patterns is cut short") }
        // Every position is a pattern that is in the file.
        for position in 0 ... Int(data[0]) {
            let pattern = Int(data[positions + position])
            let place = patterns + ((2 * (pattern - 1)) & 0xFF)
            let start = Int(self.data[place]) | Int(self.data[place + 1]) << 8
            guard place + 2 <= data.count, start < data.count else {
                throw .malformed("a MoonBlaster song whose patterns are not in the file")
            }
        }
    }

    /// A song saved in edit mode, as MoonBlaster would have saved it in user mode. Edit mode is the
    /// editor's own: after a first byte of 0xFF, the same header; then a list of all 200 positions the
    /// editor has room for (with those past the song's last as the editor left them), the song's last
    /// position again, and the places of all 76 of its patterns (from the header, not from the 0xFF),
    /// the first at 0x2D9; then the patterns, packed as user mode has them. User mode keeps the song's
    /// positions, and as many patterns as the highest of them, each where the one before it ends, and
    /// a nought after them. (So made, the two songs of the collection saved both ways, and not changed
    /// in between, are each the song as saved in user mode, byte for byte, but for its kit's name.)
    private static func userMode(fromEditMode file: [UInt8]) throws(TuneError) -> [UInt8] {
        let song = Array(file.dropFirst())
        func malformed() -> TuneError { .malformed("a MoonBlaster song saved in edit mode, not as the editor saves one") }
        let tableAt = 0x241, patternsAt = 0x2D9
        guard song.count >= patternsAt, song[0x240] == song[0] else { throw malformed() }
        let positions = Array(song[0x178 ... 0x178 + Int(song[0])])
        let count = Int(positions.max() ?? 0)
        guard (1 ... 76).contains(count), !positions.contains(0) else { throw malformed() }
        let places = (0 ..< 76).map { Int(song[tableAt + 2 * $0]) | Int(song[tableAt + 2 * $0 + 1]) << 8 }
        var result = Array(song[..<0x178]) + positions
        let table = result.count
        result += [UInt8](repeating: 0, count: 2 * count)
        for pattern in 0 ..< count {
            let start = places[pattern]
            guard (patternsAt ... song.count).contains(start) else { throw malformed() }
            // (A pattern ends where the next of them, by place, begins.)
            let end = places.filter { $0 > start && $0 <= song.count }.min() ?? song.count
            result[table + 2 * pattern] = UInt8(result.count & 0xFF)
            result[table + 2 * pattern + 1] = UInt8(result.count >> 8)
            result += song[start ..< end]
        }
        return result + [0]
    }

    /// A byte of the song as the replayer finds it in the MSX's memory, by its address there: the
    /// replayer copies the header's first 207 bytes to 0x522E and those from 0xF8 to 0x177 to 0x52FD,
    /// and finds nothing (nought) after them. A song reads out of those only if it is damaged.
    func copied(_ address: Int) -> UInt8 {
        switch address & 0xFFFF {
        case 0x522E ... 0x52FC: data[(address & 0xFFFF) - 0x522E]
        case 0x52FD ... 0x537C: data[(address & 0xFFFF) - 0x52FD + 0xF8]
        default: 0
        }
    }
}

/// A MoonBlaster kit of samples, an .MBK file: a table of where each of its fourteen samples begins
/// and ends in the Y8950's memory, and the 32 KB that is put there.
struct MoonBlasterKit {
    /// For each sample, its start and end in the Y8950's units: low, high, low, high.
    let table: [UInt8]
    let memory: [UInt8]

    init?(_ data: [UInt8]) {
        guard data.count >= 0x38 else { return nil }
        table = Array(data[0 ..< 0x38])
        memory = Array(data[0x38 ..< min(data.count, 0x38 + 0x8000)])
    }

    /// The table MoonBlaster's replayer has before a kit is loaded: fourteen samples spread over the
    /// first 32 KB.
    static let empty: [UInt8] = [
        0x00, 0x00, 0xFF, 0x03, 0x00, 0x04, 0xFF, 0x07, 0x00, 0x08, 0xFF, 0x0B, 0x00, 0x0C, 0xFF, 0x0F,
        0x00, 0x10, 0xFF, 0x13, 0x00, 0x14, 0xFF, 0x17, 0x00, 0x18, 0xFF, 0x1B, 0x00, 0x1C, 0xFF, 0x1F,
        0x00, 0x00, 0xFF, 0x07, 0x00, 0x08, 0xFF, 0x0F, 0x00, 0x10, 0xFF, 0x17, 0x00, 0x18, 0xFF, 0x1F,
        0x00, 0x00, 0xFF, 0x0F, 0x00, 0x10, 0xFF, 0x1F,
    ]

    /// The kit a song names among several, packed as `CompanionFolder.pack` brings them, by its name in
    /// any case; or failing that, the one of the song's own name.
    static func named(_ name: String, orSong song: String, in packed: [UInt8]) -> MoonBlasterKit? {
        let kits = CompanionFolder.unpack(packed)
        func stem(_ file: String) -> String {
            let letters = Array(file.utf8)
            return String(decoding: letters[..<(letters.lastIndex(of: 0x2E) ?? letters.endIndex)], as: UTF8.self).uppercased()
        }
        let wanted = name.uppercased(), own = stem(song)
        let found = kits.first { stem($0.name) == wanted } ?? kits.first { stem($0.name) == own }
        return found.flatMap { MoonBlasterKit($0.bytes) }
    }
}
