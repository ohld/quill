@preconcurrency import AVFoundation
import Foundation

/// One track's AAC file with a fixed format chosen from the first route,
/// capped at the highest rate the encoder supports.
/// Buffers in any other format (rate, channel count, interleaving) are
/// converted to it, and lost time is filled with silence so the two tracks'
/// timestamps stay aligned. Not thread-safe.
final class TrackWriter {
    struct UnsupportedFormat: Error, CustomStringConvertible {
        let format: AVAudioFormat
        var description: String { "can't convert audio format \(format)" }
    }

    let format: AVAudioFormat
    private(set) var framesWritten: AVAudioFramePosition = 0
    private let file: AVAudioFile
    private var converter: AVAudioConverter?

    /// Seconds in the file so far, filled gaps included.
    var duration: TimeInterval { Double(framesWritten) / format.sampleRate }

    /// Gaps shorter than this are clock jitter, not lost audio.
    private static let gapTolerance: TimeInterval = 0.5

    /// Apple's AAC encoder stops here. Above it `AVAudioFile` still opens the
    /// file and only the writes fail, so the track stays empty.
    private static let maxSampleRate: Double = 48_000

    init(url: URL, sampleRate deviceRate: Double, channels: AVAudioChannelCount) throws {
        let sampleRate = min(deviceRate, Self.maxSampleRate)
        format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        )!
        file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    /// Append `buffer`, which arrived `elapsed` seconds after the track's
    /// first buffer.
    func write(_ buffer: AVAudioPCMBuffer, elapsed: TimeInterval) throws {
        let expected = AVAudioFramePosition(elapsed * format.sampleRate)
        if Double(expected - framesWritten) > Self.gapTolerance * format.sampleRate {
            try writeSilence(frames: expected - framesWritten)
        }
        let converted = try convert(buffer)
        try file.write(from: converted)
        framesWritten += AVAudioFramePosition(converted.frameLength)
    }

    private func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format {
            guard let c = AVAudioConverter(from: buffer.format, to: format) else {
                throw UnsupportedFormat(format: buffer.format)
            }
            converter = c
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let converter,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { throw UnsupportedFormat(format: buffer.format) }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw error ?? UnsupportedFormat(format: buffer.format) }
        return out
    }

    private func writeSilence(frames: AVAudioFramePosition) throws {
        var left = frames
        while left > 0 {
            let n = AVAudioFrameCount(min(left, 48_000))
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n) else { return }
            silence.frameLength = n
            for channel in 0..<Int(format.channelCount) {
                memset(silence.floatChannelData![channel], 0, Int(n) * MemoryLayout<Float>.size)
            }
            try file.write(from: silence)
            framesWritten += AVAudioFramePosition(n)
            left -= AVAudioFramePosition(n)
        }
    }
}

/// Whether a track is getting onto disk. Audio can keep arriving while the
/// writer fails, so arrival and completed writes are tracked apart. Mutated
/// under the owning recorder's state lock.
struct WriteProgress {
    private var lastBufferAt: ContinuousClock.Instant?
    private var lastWriteAt: ContinuousClock.Instant?
    private var firstFailedWriteAt: ContinuousClock.Instant?

    var isFailing: Bool { firstFailedWriteAt != nil }

    mutating func write(now: ContinuousClock.Instant = .now, using writer: () throws -> Void) throws {
        lastBufferAt = now
        do {
            try writer()
        } catch {
            firstFailedWriteAt = firstFailedWriteAt ?? now
            throw error
        }
        lastWriteAt = now
        firstFailedWriteAt = nil
    }

    func status(
        recording: Bool,
        device: String?,
        captured: TimeInterval,
        now: ContinuousClock.Instant = .now
    ) -> TrackStatus {
        let writeStalledSince = firstFailedWriteAt.map { lastWriteAt ?? $0 }
        return TrackStatus(
            device: device,
            captured: captured,
            lastBufferAt: recording ? lastBufferAt : nil,
            writeStalledSince: recording ? writeStalledSince : nil,
            now: now
        )
    }
}
