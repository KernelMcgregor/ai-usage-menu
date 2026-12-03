import AppKit
import AVFoundation

/// Plays the "Input needed" sound. Apple's message tones (Note, Messages, Tri-Tone) are read from the system's
/// tone library and boosted, since plain playback is capped at the system volume; other names are macOS alert
/// sounds played as they are.
@MainActor
enum AlertSound {
    static let tones = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/AlertTones")
    static let toneFiles = ["Note": "Modern/Note.m4r", "Messages": "ReceivedMessage.caf", "Tri-Tone": "Classic/Tri-Tone.m4r"]
    /// About twice as loud as plain playback.
    static let gain: Float = 6
    /// Long tones (Note is 4.4 s) are cut here.
    static let maxSeconds = 2.0

    private static var engine: AVAudioEngine?
    private static var generation = 0

    static func play(_ name: String) {
        guard name != "None" else { return }
        guard let path = toneFiles[name], let file = try? AVAudioFile(forReading: tones.appendingPathComponent(path)) else {
            // A macOS alert sound, or a tone this macOS version does not have.
            (NSSound(named: NSSound.Name(name)) ?? NSSound(named: "Ping"))?.play()
            return
        }
        engine?.stop()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let boost = AVAudioUnitEQ(numberOfBands: 0)
        boost.globalGain = gain
        engine.attach(player)
        engine.attach(boost)
        engine.connect(player, to: boost, format: file.processingFormat)
        engine.connect(boost, to: engine.mainMixerNode, format: file.processingFormat)
        let frames = min(file.length, AVAudioFramePosition(file.processingFormat.sampleRate * maxSeconds))
        player.scheduleSegment(file, startingFrame: 0, frameCount: AVAudioFrameCount(frames), at: nil)
        do { try engine.start() } catch { NSSound(named: "Ping")?.play(); return }
        player.play()
        self.engine = engine
        generation += 1
        let current = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((maxSeconds + 0.5) * 1_000_000_000))
            guard generation == current else { return }
            Self.engine?.stop()
            Self.engine = nil
        }
    }
}
