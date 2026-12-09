import AVFoundation

/// Converts mic tap buffers (device rate, any channel count) to the 16 kHz mono float32 samples
/// PoopeyASR reads. Keeps one `AVAudioConverter` so its filter state carries across buffers.
/// Called only from the tap thread, one buffer at a time, hence `@unchecked Sendable`.
final class MonoResampler: @unchecked Sendable {
    private let output = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: PoopeyProtocol.sampleRate, channels: 1, interleaved: false
    )!
    private var converter: AVAudioConverter?

    func resample(_ buffer: AVAudioPCMBuffer) -> [Float] {
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: output)
            converter?.downmix = true
        }
        guard let converter, buffer.frameLength > 0 else { return [] }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }

        let source = OneShot(buffer)
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            guard let next = source.take() else { status.pointee = .noDataNow; return nil }
            status.pointee = .haveData
            return next
        }
        if let error {
            NSLog("[Meeting/Dictation] resample failed: %@", error.localizedDescription)
            return []
        }
        guard let samples = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
    }

    /// Hands the converter its input exactly once per call.
    private final class OneShot: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func take() -> AVAudioPCMBuffer? { defer { buffer = nil }; return buffer }
    }
}
