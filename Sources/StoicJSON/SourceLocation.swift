/// A position in JSON source text.
///
/// Three numbers, because three audiences need three different ones: `offset`
/// is for code that slices the original bytes, `line` and `column` are for a
/// person looking at an editor. The column counts Unicode scalars, not bytes
/// and not grapheme clusters: an editor's caret moves by characters the user
/// can see, and a byte count would point into the middle of any accented
/// letter on the line, while a grapheme count would depend on the Unicode
/// version of whoever renders the message.
///
/// A line ends at `\n`, at `\r\n`, or at a lone `\r`, so a file with classic
/// Mac line endings still reports sensible lines. A leading byte order mark
/// counts toward `offset` but not toward `column`.
public struct SourceLocation: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// Distance in UTF-8 bytes from the start of the input, starting at 0.
    public var offset: Int

    /// The line, starting at 1.
    public var line: Int

    /// The column in Unicode scalars from the start of the line, starting at 1.
    public var column: Int

    public init(offset: Int, line: Int, column: Int) {
        self.offset = offset
        self.line = line
        self.column = column
    }

    public static func < (lhs: SourceLocation, rhs: SourceLocation) -> Bool {
        lhs.offset < rhs.offset
    }

    /// `line:column`, the form editors and compilers print.
    public var description: String { "\(line):\(column)" }
}

/// The text a value or a key occupies: `start` is the first byte, `end` is
/// the position just past the last, so the range is half-open like every
/// Swift range.
public struct SourceRange: Sendable, Hashable, CustomStringConvertible {
    public var start: SourceLocation
    public var end: SourceLocation

    public init(start: SourceLocation, end: SourceLocation) {
        self.start = start
        self.end = end
    }

    /// The UTF-8 byte offsets this range covers.
    public var offsets: Range<Int> { start.offset..<max(start.offset, end.offset) }

    public var description: String { "\(start)-\(end)" }
}

struct LineMap: Sendable {
    let lineStarts: [Int]

    init(bytes: [UInt8], textStart: Int) {
        var starts = [textStart]
        var index = textStart
        let count = bytes.count
        while index < count {
            let byte = bytes[index]
            if byte == 0x0A {
                starts.append(index + 1)
            } else if byte == 0x0D, index + 1 >= count || bytes[index + 1] != 0x0A {
                starts.append(index + 1)
            }
            index += 1
        }
        lineStarts = starts
    }

    func location(ofOffset offset: Int, in bytes: [UInt8]) -> SourceLocation {
        let clamped = min(max(offset, 0), bytes.count)
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= clamped { low = middle } else { high = middle - 1 }
        }
        let lineStart = min(lineStarts[low], clamped)
        return SourceLocation(
            offset: clamped,
            line: low + 1,
            column: 1 + Self.scalarCount(in: bytes, from: lineStart, to: clamped)
        )
    }

    func locations(ofOffsets offsets: [Int], in bytes: [UInt8]) -> [SourceLocation] {
        var result = [SourceLocation](repeating: SourceLocation(offset: 0, line: 1, column: 1), count: offsets.count)
        var line = 0
        var counted = lineStarts[0]
        var column = 0
        for index in offsets.indices.sorted(by: { offsets[$0] < offsets[$1] }) {
            let offset = min(max(offsets[index], 0), bytes.count)
            while line + 1 < lineStarts.count, lineStarts[line + 1] <= offset {
                line += 1
                counted = lineStarts[line]
                column = 0
            }
            if offset > counted {
                column += Self.scalarCount(in: bytes, from: counted, to: offset)
                counted = offset
            }
            result[index] = SourceLocation(offset: offset, line: line + 1, column: 1 + (offset < counted ? 0 : column))
        }
        return result
    }

    static func locate(offset: Int, in bytes: [UInt8], textStart: Int) -> SourceLocation {
        let clamped = min(max(offset, 0), bytes.count)
        var line = 1
        var lineStart = min(textStart, clamped)
        var index = min(textStart, clamped)
        while index < clamped {
            let byte = bytes[index]
            if byte == 0x0A {
                line += 1
                lineStart = index + 1
            } else if byte == 0x0D, index + 1 >= bytes.count || bytes[index + 1] != 0x0A {
                line += 1
                lineStart = index + 1
            }
            index += 1
        }
        return SourceLocation(
            offset: clamped,
            line: line,
            column: 1 + scalarCount(in: bytes, from: lineStart, to: clamped)
        )
    }

    private static func scalarCount(in bytes: [UInt8], from: Int, to: Int) -> Int {
        var count = 0
        var index = from
        while index < to {
            if bytes[index] & 0xC0 != 0x80 { count += 1 }
            index += 1
        }
        return count
    }
}
