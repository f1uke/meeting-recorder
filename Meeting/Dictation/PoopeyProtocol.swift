import Foundation

/// One line the PoopeyASR sidecar writes to stdout.
enum PoopeyEvent: Equatable, Sendable {
    /// The model is loaded; frames written from now on are transcribed.
    case ready
    /// New text appended to the utterance. The stream is append-only.
    case delta(String)
    /// The utterance ended. `delta` is the last new text, `text` the whole utterance.
    case final(delta: String, text: String)
}

/// The sidecar's wire format (`Meeting/Resources/poopeyasr_sidecar.py`).
///
/// stdin: frames of `[u32 little-endian n][n float32 samples, 16 kHz mono]`; `n = 0` ends the utterance.
/// stdout: one JSON object per line: `{"ready": true}`, `{"delta": "..."}`,
/// or `{"delta": "...", "final": "...", "done": true}`.
enum PoopeyProtocol {
    static let sampleRate: Double = 16_000

    static func frame(_ samples: [Float]) -> Data {
        var count = UInt32(samples.count).littleEndian
        var data = Data(bytes: &count, count: 4)
        samples.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress, count: $0.count)) }
        return data
    }

    static let endOfUtterance = frame([])

    struct ParseError: Error, Equatable {
        let line: String
    }

    static func parse(line: String) throws -> PoopeyEvent {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError(line: line)
        }
        if object["ready"] as? Bool == true { return .ready }
        let delta = object["delta"] as? String
        if object["done"] as? Bool == true, let text = object["final"] as? String {
            return .final(delta: delta ?? "", text: text)
        }
        if let delta { return .delta(delta) }
        throw ParseError(line: line)
    }
}

/// Turns the sidecar's append-only deltas into the text to type, adding one space at each
/// Thai/Latin boundary (the model writes `มีerrorบอกว่า`). Whether a space goes before a chunk is
/// decided when that chunk arrives, which is the one-syllable lookahead: the previous typed
/// character's script is already known by then.
struct LiveTextSpacer {
    private enum Script { case thai, latin, other }

    private var last: Script?

    mutating func push(_ delta: String) -> String {
        var out = ""
        for ch in delta {
            let script = Self.script(of: ch)
            if last == nil && script == .other && ch.isWhitespace { continue }
            if let last, last != script, last != .other, script != .other {
                out.append(" ")
            }
            out.append(ch)
            last = script
        }
        return out
    }

    private static func script(of ch: Character) -> Script {
        guard let scalar = ch.unicodeScalars.first else { return .other }
        if (0x0E00...0x0E7F).contains(scalar.value) { return .thai }
        if scalar.isASCII, ch.isLetter || ch.isNumber { return .latin }
        return .other
    }
}
