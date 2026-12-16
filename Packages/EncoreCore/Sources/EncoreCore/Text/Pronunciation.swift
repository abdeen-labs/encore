import Foundation

/// Applies the user's pronunciation list to text before synthesis.
///
/// - Whole words only, judged with Unicode letter/number/mark classes ("Nguyen" matches in "Nguyen's"
///   but not in "Nguyenville"). Edges written in scripts without spaces (Chinese, Japanese, Thai…) need no boundary.
/// - Case sensitivity per entry; case-insensitive comparison is Unicode-aware.
/// - Longest term first at each position, then left to right; replaced text is never scanned again.
/// - Tag-like spans (`[laugh]`, `<break time="1s"/>`, `[voice: Nguyen]`) are copied untouched.
/// - Whitespace inside a term matches any single whitespace character; straight and curly apostrophes match each other.
public struct PronunciationApplier: Sendable {
    struct Rule: Sendable {
        var term: [Character]
        /// Folded ASCII byte per position, or `0` if that position is non-ASCII or whitespace.
        var foldedASCII: [UInt8]
        var folded: [String]
        var replacement: String
        var caseSensitive: Bool
        var checkLeft: Bool
        var checkRight: Bool
    }

    /// Direct O(1) lookup table for rules starting with an ASCII byte (0…127).
    private var asciiBuckets: [[Rule]] = Array(repeating: [], count: 128)
    /// Fallback hash table for rules starting with a non-ASCII character.
    private var nonASCIIBuckets: [String: [Rule]] = [:]
    private var ruleCount = 0

    public init(entries: [PronunciationEntry]) {
        for e in entries where e.enabled {
            let term = Array(e.term.trimmed())
            guard let first = term.first, let last = term.last else { continue }
            let folded = term.map(Self.fold)
            let foldedASCII = term.map(Self.foldASCIIByte)
            let rule = Rule(term: term, foldedASCII: foldedASCII, folded: folded, replacement: e.replacement,
                            caseSensitive: e.caseSensitive,
                            checkLeft: TextClass.isWordCharacter(first) && !TextClass.isNoSpaceScript(first),
                            checkRight: TextClass.isWordCharacter(last) && !TextClass.isNoSpaceScript(last))
            let firstByte = foldedASCII[0]
            if firstByte != 0 {
                asciiBuckets[Int(firstByte)].append(rule)
            } else {
                nonASCIIBuckets[folded[0], default: []].append(rule)
            }
            ruleCount += 1
        }
        for i in 0..<128 where asciiBuckets[i].count > 1 {
            asciiBuckets[i].sort { $0.term.count > $1.term.count }
        }
        for k in nonASCIIBuckets.keys where nonASCIIBuckets[k]!.count > 1 {
            nonASCIIBuckets[k]!.sort { $0.term.count > $1.term.count }
        }
    }

    public var isEmpty: Bool { ruleCount == 0 }

    public func apply(to text: String) -> String {
        guard ruleCount > 0, !text.isEmpty else { return text }
        let chars = Array(text)
        let n = chars.count
        let hasNonASCII = !nonASCIIBuckets.isEmpty

        // Protected offsets from tag ranges (-1 means not a protected tag start).
        var protectedEnd = [Int]()
        let tags = TagLexer.scan(text)
        if !tags.isEmpty {
            protectedEnd = [Int](repeating: -1, count: n)
            var offset = 0
            var i = text.startIndex
            var t = 0
            var tagStartOffset = -1
            while i < text.endIndex, t < tags.count {
                if i == tags[t].range.lowerBound { tagStartOffset = offset }
                i = text.index(after: i); offset += 1
                if i == tags[t].range.upperBound, tagStartOffset >= 0 {
                    protectedEnd[tagStartOffset] = offset; tagStartOffset = -1; t += 1
                }
            }
        }
        let hasProtected = !protectedEnd.isEmpty

        var out = ""
        var copyStart = 0
        var didReplace = false
        var p = 0
        outer: while p < n {
            if hasProtected, protectedEnd[p] >= 0 {
                p = protectedEnd[p]
                continue
            }
            let c = chars[p]
            let fb = Self.foldASCIIByte(c)
            let rules: [Rule]?
            if fb != 0 {
                let b = asciiBuckets[Int(fb)]
                rules = b.isEmpty ? nil : b
            } else if hasNonASCII {
                rules = nonASCIIBuckets[Self.fold(c)]
            } else {
                rules = nil
            }
            if let rules {
                for r in rules where p + r.term.count <= n {
                    if r.checkLeft, p > 0, Self.joins(chars[p - 1]) { continue }
                    let end = p + r.term.count
                    if r.checkRight, end < n, Self.joins(chars[end]) { continue }
                    var ok = true
                    for k in 0..<r.term.count {
                        let idx = p + k
                        if k > 0, hasProtected, protectedEnd[idx] >= 0 { ok = false; break }
                        let a = chars[idx], b = r.term[k]
                        if b.isWhitespace {
                            if !a.isWhitespace { ok = false; break }
                            continue
                        }
                        if r.caseSensitive {
                            if !Self.same(a, b) { ok = false; break }
                        } else {
                            let rb = r.foldedASCII[k]
                            if rb != 0 {
                                if Self.foldASCIIByte(a) != rb { ok = false; break }
                            } else if Self.fold(a) != r.folded[k] {
                                ok = false; break
                            }
                        }
                    }
                    if ok {
                        if !didReplace {
                            out.reserveCapacity(text.utf8.count)
                            didReplace = true
                        }
                        if copyStart < p { out.append(contentsOf: chars[copyStart..<p]) }
                        out.append(r.replacement)
                        p = end
                        copyStart = end
                        continue outer
                    }
                }
            }
            p += 1
        }
        guard didReplace else { return text }
        if copyStart < n { out.append(contentsOf: chars[copyStart..<n]) }
        return out
    }

    /// Whether a neighboring character continues the word (so a match here isn't a whole word).
    @inline(__always) private static func joins(_ c: Character) -> Bool {
        if let a = c.asciiValue {
            return (a >= 0x41 && a <= 0x5A) || (a >= 0x61 && a <= 0x7A) || (a >= 0x30 && a <= 0x39)
        }
        return TextClass.isWordCharacter(c) && !TextClass.isNoSpaceScript(c)
    }

    @inline(__always) private static func same(_ a: Character, _ b: Character) -> Bool { a == b || (isApostrophe(a) && isApostrophe(b)) }
    @inline(__always) private static func isApostrophe(_ c: Character) -> Bool { c == "'" || c == "’" || c == "‘" }

    /// Fast folded ASCII byte (1…127) for ASCII characters and curly apostrophes; 0 for non-ASCII or NUL.
    @inline(__always) private static func foldASCIIByte(_ c: Character) -> UInt8 {
        if let a = c.asciiValue {
            return (a >= 0x41 && a <= 0x5A) ? (a &+ 32) : a
        }
        if c == "’" || c == "‘" { return 0x27 } // '\''
        return 0
    }

    static func fold(_ c: Character) -> String { isApostrophe(c) ? "'" : String(c).lowercased() }
}
