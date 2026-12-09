// Types a real PoopeyASR transcript into the frontmost field the way live dictation does, using the
// app's own TextInjector.type and LiveTextSpacer, so Thai vowels and tone marks can be checked per app.
//
// usage: tools/poopeyasr/typing-check/run.sh <clip.wav> [delay seconds before typing]
// Writes the expected text to stdout's last line; compare it with what the target field holds.
import AVFoundation
import Foundation

let args = CommandLine.arguments
let wav = URL(fileURLWithPath: args[1])
let delay = args.count > 2 ? Double(args[2])! : 3
let install = PoopeyInstall.standard
let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../Meeting/Resources/poopeyasr_sidecar.py").standardized

let file = try AVAudioFile(forReading: wav)
let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
try file.read(into: buffer)
let resampled = MonoResampler().resample(buffer)

let sidecar = PoopeySidecar(launch: .init(executable: install.python,
                                          arguments: ["-I", script.path, install.modelFolder.path]))
let done = DispatchSemaphore(value: 0)
final class Box: @unchecked Sendable { var spacer = LiveTextSpacer(); var typed = "" }
let box = Box()
FileHandle.standardError.write("typing in \(delay) s, focus the target field\n".data(using: .utf8)!)
Thread.sleep(forTimeInterval: delay)
let id = sidecar.beginUtterance(.init(
    onEvent: { event in
        switch event {
        case .ready: break
        case .delta(let d): let t = box.spacer.push(d); box.typed += t; TextInjector.type(t)
        case .final(let d, _): let t = box.spacer.push(d); box.typed += t; TextInjector.type(t); done.signal()
        }
    },
    onDeath: { print("sidecar died"); done.signal() }
))
for start in stride(from: 0, to: resampled.count, by: 1600) {  // real time, 100 ms pieces
    sidecar.feed(Array(resampled[start..<min(start + 1600, resampled.count)]), to: id)
    Thread.sleep(forTimeInterval: 0.1)
}
sidecar.endUtterance(id)
done.wait()
Thread.sleep(forTimeInterval: 1)
sidecar.shutdown()
print(box.typed)
