import AppKit
import AVFoundation

/// Plays the "Input needed" sound. Apple's message tones (Note, Messages, Tri-Tone) are read from the system's
/// tone library and saved once, boosted, to the app's cache folder, since plain playback is capped at the
/// system volume; other names are macOS alert sounds played as they are.
@MainActor
enum AlertSound {
    static let tones = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/AlertTones")
    static let toneFiles = ["Note": "Modern/Note.m4r", "Messages": "ReceivedMessage.caf", "Tri-Tone": "Classic/Tri-Tone.m4r"]
    /// About twice as loud as plain playback (+6 dB), clipped at full scale.
    static let boost: Float = 2
    /// Long tones (Note is 4.4 s) are cut here, with a short fade so the cut does not click.
    static let maxSeconds = 2.0
    static let fadeSeconds = 0.15

    private static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AI Usage Menu", isDirectory: true)
    /// Kept so the sound is not released while it plays.
    private static var playing: NSSound?

    static func play(_ name: String) {
        guard name != "None" else { return }
        let sound = boosted(name).flatMap { NSSound(contentsOf: $0, byReference: false) }
            // A macOS alert sound, or a tone this macOS version does not have.
            ?? NSSound(named: NSSound.Name(name)) ?? NSSound(named: "Ping")
        playing?.stop()
        playing = sound
        sound?.play()
    }

    /// The boosted copy of a message tone, made on first use. Nil for other sounds or when the tone is missing.
    static func boosted(_ name: String) -> URL? {
        guard let path = toneFiles[name] else { return nil }
        let output = cache.appendingPathComponent("\(name)-x\(Int(boost)).caf")
        if FileManager.default.fileExists(atPath: output.path) { return output }
        do {
            let source = try AVAudioFile(forReading: tones.appendingPathComponent(path))
            let format = source.processingFormat
            let frames = AVAudioFrameCount(min(source.length, AVAudioFramePosition(format.sampleRate * maxSeconds)))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let channels = buffer.floatChannelData else { return nil }
            try source.read(into: buffer, frameCount: frames)
            let count = Int(buffer.frameLength)
            let fade = min(count, Int(format.sampleRate * fadeSeconds))
            for channel in 0..<Int(format.channelCount) {
                let samples = channels[channel]
                for index in 0..<count {
                    let remaining = count - index
                    let ramp: Float = remaining < fade ? Float(remaining) / Float(fade) : 1
                    samples[index] = max(-1, min(1, samples[index] * boost)) * ramp
                }
            }
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            // Written in its own scope so the file is closed before it is played.
            do {
                let file = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                try file.write(from: buffer)
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
    }
}
