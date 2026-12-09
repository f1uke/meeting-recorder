import AppKit
import CoreGraphics

/// Injects transcribed text into whatever field currently has focus in the
/// frontmost app. Whole-clip engines paste (pasteboard round-trip plus a
/// synthetic Command-V, clipboard restored). The live engine types each new
/// piece as Unicode key events so the clipboard is never touched mid-speech.
/// Never activates this app, so the target field keeps focus.
enum TextInjector {
    /// Stamped on every key event `type(_:)` posts (`eventSourceUserData`) so the
    /// dictation hotkey tap can tell them from the user's own keys.
    static let syntheticEventTag: Int64 = 0x4D45_4554  // "MEET"

    private static let typingQueue = DispatchQueue(label: "dev.fluke.meeting.dictation.typing")

    /// Types `text` at the cursor, one grapheme cluster per key event so Thai vowels and
    /// tone marks always travel with their base letter. Calls are typed in order.
    static func type(_ text: String) {
        guard !text.isEmpty else { return }
        typingQueue.async {
            let source = CGEventSource(stateID: .privateState)
            source?.userData = syntheticEventTag
            for cluster in text {
                postUnicode(Array(String(cluster).utf16), source: source)
            }
        }
    }

    /// A key event carries at most 20 UTF-16 units.
    private static func postUnicode(_ units: [UniChar], source: CGEventSource?) {
        for start in stride(from: 0, to: units.count, by: 20) {
            let chunk = Array(units[start..<min(start + 20, units.count)])
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.post(tap: .cgSessionEventTap)
            }
        }
    }

    /// Concatenate segment texts into one clean line: trim each, join with a
    /// single space, collapse internal whitespace runs.
    static func joinSegments(_ segments: [TranscriptSegment]) -> String {
        let joined = segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let collapsed = joined
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed
    }

    /// Snapshot the current pasteboard string (nil if none).
    static func snapshotString() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    /// Restore a previously snapshotted string, clearing whatever we wrote.
    static func restoreString(_ saved: String?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let saved { pb.setString(saved, forType: .string) }
    }

    /// Paste `text` at the current cursor. No-op if blank.
    @MainActor
    static func inject(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let saved = snapshotString()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(trimmed, forType: .string)

        postCommandV()

        // Restore after the paste has read the pasteboard. 120ms is enough
        // for the frontmost app to service the Command-V; sooner risks
        // pasting the restored (old) value.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            restoreString(saved)
        }
    }

    private static func postCommandV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9  // 'v'
        let down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false)
        up?.flags = .maskCommand
        down?.post(tap: .cgSessionEventTap)
        up?.post(tap: .cgSessionEventTap)
    }
}
