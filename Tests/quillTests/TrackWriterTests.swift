import AVFoundation
import XCTest
@testable import quill

final class TrackWriterTests: XCTestCase {
    /// Regression for the 2026-10-31 empty mic track: capture restarts on a
    /// new route (different rate and channel count) must keep writing to the
    /// same file, with the dead interval padded so the track stays aligned.
    func testRouteChangeResamplesAndPadsGap() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }

        let expected = 48_000.0 * 4
        do {
            let writer = try TrackWriter(url: url, sampleRate: 48_000, channels: 1)
            // 1 s from a 3-channel 48 kHz route.
            try writer.write(tone(sampleRate: 48_000, channels: 3, seconds: 1), elapsed: 0)
            // Route dies, capture resumes 3 s later on a 1-channel 24 kHz route.
            try writer.write(tone(sampleRate: 24_000, channels: 1, seconds: 1), elapsed: 3)
            XCTAssertEqual(Double(writer.framesWritten), expected, accuracy: 48_000 * 0.05)
        }  // releasing the writer finalizes the AAC file

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(Double(file.length), expected, accuracy: 48_000 * 0.1)
    }

    /// Regression for 2026-12-16…25: MacBook speakers set to 96 kHz made every
    /// system-audio write fail, because Apple's AAC encoder stops at 48 kHz.
    /// The file opened without an error and stayed empty for whole calls.
    func testSystemTrackIsRecordedAtEveryOutputRate() throws {
        for rate in [24_000.0, 44_100, 48_000, 88_200, 96_000, 192_000] {
            let (left, right) = try record(rate: rate, channels: 2, interleaved: true, tones: [1_000, 400])
            XCTAssertEqual(left.seconds, 1, accuracy: 0.05, "duration at \(rate) Hz")
            XCTAssertEqual(left.frequency, 1_000, accuracy: 20, "left tone at \(rate) Hz")
            XCTAssertEqual(try XCTUnwrap(right).frequency, 400, accuracy: 20, "right tone at \(rate) Hz")
        }
    }

    func testMicTrackIsRecordedAtEveryInputRate() throws {
        for rate in [16_000.0, 24_000, 48_000, 96_000, 192_000] {
            let (mono, _) = try record(rate: rate, channels: 1, interleaved: false, tones: [1_000])
            XCTAssertEqual(mono.seconds, 1, accuracy: 0.05, "duration at \(rate) Hz")
            XCTAssertEqual(mono.frequency, 1_000, accuracy: 20, "tone at \(rate) Hz")
        }
    }

    private struct Channel { let seconds, frequency: Double }

    /// Write one second in the 512-frame buffers Core Audio delivers, finalize
    /// the file, and measure what a reader gets back from disk.
    private func record(
        rate: Double, channels: AVAudioChannelCount, interleaved: Bool, tones: [Double]
    ) throws -> (Channel, Channel?) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("track-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: interleaved
        )!
        do {
            let writer = try TrackWriter(url: url, sampleRate: rate, channels: channels)
            for start in stride(from: 0, to: Int(rate), by: 512) {
                let frames = min(512, Int(rate) - start)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
                buffer.frameLength = AVAudioFrameCount(frames)
                for (channel, tone) in tones.enumerated() {
                    let samples = buffer.floatChannelData![channel]
                    for i in 0..<frames {
                        samples[i * buffer.stride] = Float(0.3 * sin(Double(start + i) * 2 * .pi * tone / rate))
                    }
                }
                try writer.write(buffer, elapsed: Double(start) / rate)
            }
        }

        let file = try AVAudioFile(forReading: url)
        let audio = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length) + 1
        )!
        try file.read(into: audio)
        let seconds = Double(audio.frameLength) / file.processingFormat.sampleRate
        let measured = (0..<Int(audio.format.channelCount)).map { channel in
            let samples = UnsafeBufferPointer(
                start: audio.floatChannelData![channel], count: Int(audio.frameLength)
            )
            let risingEdges = zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            return Channel(seconds: seconds, frequency: Double(risingEdges) / seconds)
        }
        return (measured[0], measured.count > 1 ? measured[1] : nil)
    }

    /// Regression for 2026-11-16: a 24 kHz tap on a 48 kHz device made
    /// `installTap` raise an uncatchable exception, so start failed silently.
    func testTapRateMismatchThrowsInsteadOfReachingInstallTap() {
        XCTAssertNoThrow(try MicRecorder.checkTapRate(48_000, deviceRate: 48_000))
        XCTAssertThrowsError(try MicRecorder.checkTapRate(24_000, deviceRate: 48_000))
    }

    private func tone(sampleRate: Double, channels: AVAudioChannelCount, seconds: Double) -> AVAudioPCMBuffer {
        // >2 channels need a layout; a discrete layout matches what the
        // MacBook mic array reports.
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for ch in 0..<Int(channels) {
            for i in 0..<Int(frames) {
                buffer.floatChannelData![ch][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / Float(sampleRate))
            }
        }
        return buffer
    }
}
