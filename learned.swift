// learned.swift: words the person always has to retype by hand. The detector leaves some words alone on purpose, the short
// ones most of all: «jr» may be «ок» or a pair of letters, and at a line's start nothing around it tells. The person knows,
// and says so with the Retype key or the language key. The same word retyped to the same reading twice is learned: from
// then on it is fixed at its Space like any other. An undo already teaches the opposite (Exceptions); this is its other half.
//
// Learned words live in the same file and window as the exceptions, a line «jr → ок» each, so they are seen, added and
// deleted in one place. The first of the two times is remembered only in memory, until Retyper quits.
import Foundation

struct Learned: Equatable {
    static let arrow = " → "
    var typed: String, written: String

    /// «jr → ок», also as a person may type it: «jr->ок», «jr → ок». nil: an ordinary exception.
    init?(line: String) {
        for a in ["→", "->"] {
            guard let r = line.range(of: a) else { continue }
            self.init(typed: String(line[..<r.lowerBound]), written: String(line[r.upperBound...]))
            return
        }
        return nil
    }

    /// Two letters at least on both sides, one word each, and no comma: the window's field ends a tag at one.
    init?(typed: String, written: String) {
        let t = Learned.norm(typed), w = Learned.norm(written)
        func fits(_ s: String) -> Bool { s.filter(\.isLetter).count >= 2 && s.count <= 40 && !s.contains { $0.isWhitespace || $0 == "," || $0 == "→" } }
        guard fits(t), fits(w), t != w else { return nil }
        self.typed = t; self.written = w
    }

    var line: String { typed + Learned.arrow + written }
    static func norm(_ s: String) -> String { s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether a learned word is fixed here. Not right after a word of the script it was typed in, with nothing to say the
    /// whole line is a slip: «it is jr» may be anything, «jr» at a line's start or after «привет» is «ок».
    static func fits(after previous: String?, typedIn script: Script) -> Bool {
        guard let c = previous?.first(where: { $0.isLetter }) else { return true }
        return Detector.script(of: c) != script
    }
}

/// What was retyped by hand since Retyper started, until it is learned at the second time.
struct Lessons {
    static let times = 2
    private var seen: [String: Int] = [:]

    /// One more word retyped by hand and left so. True when that makes it learned.
    mutating func add(_ l: Learned) -> Bool {
        let n = (seen[l.line] ?? 0) + 1
        seen[l.line] = n >= Lessons.times ? nil : n
        if seen.count > 500 { seen = [:] }
        return n >= Lessons.times
    }

    /// Taken back: it starts from nothing.
    mutating func forget(_ typed: String) { let t = Learned.norm(typed) + Learned.arrow; seen = seen.filter { !$0.key.hasPrefix(t) } }
}
