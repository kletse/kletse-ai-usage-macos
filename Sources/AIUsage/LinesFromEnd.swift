import Foundation

/// Reads a file's lines last first, a chunk at a time from the end, and stops at the first line
/// `match` returns a value for. Finding something near the end of a log of many megabytes then
/// reads only the end of it. Lines are raw bytes without their "\n", so invalid UTF-8 anywhere
/// else in the file doesn't matter; empty lines are skipped. Throws if the file can't be read.
func firstLineFromEnd<T>(
    of url: URL,
    chunkSize: Int = 64 * 1024,
    where match: (Data) -> T?
) throws -> T? {
    precondition(chunkSize > 0)
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }

    var position = try handle.seekToEnd()
    // A line that started in a chunk not read yet: its pieces so far, the latest read (the
    // earliest in the file) last. They are joined once its start turns up, so a line longer than
    // a chunk costs one copy rather than one per chunk.
    var pieces: [Data] = []
    while position > 0 {
        let step = min(UInt64(chunkSize), position)
        position -= step
        try handle.seek(toOffset: position)
        guard let chunk = try handle.read(upToCount: Int(step)), chunk.count == Int(step) else {
            throw CocoaError(.fileReadUnknown)
        }
        var end = chunk.endIndex
        while let newline = chunk[chunk.startIndex..<end].lastIndex(of: UInt8(ascii: "\n")) {
            let head = chunk[(newline + 1)..<end]
            let line = pieces.isEmpty ? head : Data(([head] + pieces.reversed()).joined())
            pieces.removeAll()
            if !line.isEmpty, let found = match(line) { return found }
            end = newline
        }
        if end > chunk.startIndex { pieces.append(chunk[chunk.startIndex..<end]) }
    }
    // What is left is the file's first line.
    guard !pieces.isEmpty else { return nil }
    return match(Data(pieces.reversed().joined()))
}
