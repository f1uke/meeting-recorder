import AVFoundation
import XCTest
@testable import Meeting

final class MonoResamplerTests: XCTestCase {
    /// 48 kHz stereo tap buffers become 16 kHz mono with the signal kept.
    func test_48kStereo_becomes16kMono_atOneThirdTheFrames() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let resampler = MonoResampler()
        var out: [Float] = []
        var countAfterOneSecond = 0
        for chunk in 0..<20 {
            if chunk == 10 { countAfterOneSecond = out.count }
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
            buffer.frameLength = 4_800
            for ch in 0..<2 {
                let data = buffer.floatChannelData![ch]
                for i in 0..<4_800 {
                    data[i] = 0.5 * sin(2 * .pi * 440 * Float(chunk * 4_800 + i) / 48_000)
                }
            }
            out += resampler.resample(buffer)
        }
        // The converter primes on the first buffers (~16 ms short), then keeps pace: no cumulative loss.
        XCTAssertEqual(out.count - countAfterOneSecond, 16_000, accuracy: 100, "the second second of audio")
        XCTAssertEqual(Double(out.count), 32_000, accuracy: 400, "2 s of audio, minus the held tail")
        let rms = sqrt(out.dropFirst(1_000).map { $0 * $0 }.reduce(0, +) / Float(out.count - 1_000))
        XCTAssertEqual(rms, 0.5 / sqrt(2), accuracy: 0.05, "downmix keeps the level of identical channels")
    }
}
