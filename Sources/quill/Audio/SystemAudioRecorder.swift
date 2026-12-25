import AVFoundation
import CoreAudio
import Foundation

/// Records all system audio output to a file via a Core Audio process tap
/// (macOS 14.2+). No virtual device, no kernel extension — the tap mixes every
/// process's output to stereo and hands us buffers through a private aggregate
/// device. First use triggers the one-time "System Audio Recording" TCC prompt
/// and lights the purple recording indicator while active.
final class SystemAudioRecorder {
    enum RecorderError: Error, CustomStringConvertible {
        case tapCreationFailed(OSStatus)
        case tapFormatUnreadable(OSStatus)
        case aggregateCreationFailed(OSStatus)
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)
        case fileCreationFailed(Error)

        var description: String {
            switch self {
            case .tapCreationFailed(let s):
                return "process tap creation failed (OSStatus \(s)) — check System Settings → Privacy & Security → Screen & System Audio Recording"
            case .tapFormatUnreadable(let s): return "couldn't read tap stream format (OSStatus \(s))"
            case .aggregateCreationFailed(let s): return "aggregate device creation failed (OSStatus \(s))"
            case .ioProcCreationFailed(let s): return "IO proc creation failed (OSStatus \(s))"
            case .deviceStartFailed(let s): return "device start failed (OSStatus \(s))"
            case .fileCreationFailed(let e): return "output file creation failed: \(e)"
            }
        }
    }

    /// Serializes lifecycle work with the Core Audio IOProc. Lifecycle methods
    /// hold it throughout; the realtime callback uses `try()` so it never
    /// blocks. Acquiring it in stop therefore also waits for any active file
    /// write to finish before the file is released.
    private let stateLock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private let queue = DispatchQueue(label: "com.ohld.quill.system-tap")
    private var recording = false
    private var generation: UInt64 = 0
    private var capturedFirstBufferAt: Date?
    private var progress = WriteProgress()
    private var sampleRate: Double = 0

    var status: TrackStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return progress.status(recording: recording, sampleRate: sampleRate)
    }

    /// Wall-clock time of the first captured buffer — the track's true start,
    /// used to offset-align the two tracks' transcript timestamps.
    var firstBufferAt: Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return capturedFirstBufferAt
    }

    /// Start capturing system audio, encoding AAC into `url` (use a .caf
    /// extension). A clean stop is still required to finalize AAC packet
    /// metadata.
    func start(writingTo url: URL) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !recording else { return }

        generation &+= 1
        capturedFirstBufferAt = nil
        progress = WriteProgress()

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "quill system tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr else { throw RecorderError.tapCreationFailed(status) }
        tapID = newTapID

        do {
            let format = try tapStreamFormat()
            sampleRate = format.sampleRate
            try createAggregateDevice(tapUUID: description.uuid)
            file = try makeFile(url: url, format: format)
            try installIOProc(format: format, generation: generation)
        } catch {
            cleanup()
            throw error
        }

        recording = true
    }

    /// Stop capturing and finalize the file. Idempotent.
    func stop() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard recording else { return }

        recording = false
        generation &+= 1
        // No IOProc can be writing here: an existing writer had to release
        // this lock first, and new callbacks use try() and are rejected by the
        // generation check. Releasing now finalizes AAC before stop returns.
        file = nil
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
        }
        cleanup()
    }

    // MARK: -

    private func tapStreamFormat() throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            throw RecorderError.tapFormatUnreadable(status)
        }
        return format
    }

    private func createAggregateDevice(tapUUID: UUID) throws {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "quill-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [[String: Any]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newAggregateID)
        guard status == noErr else { throw RecorderError.aggregateCreationFailed(status) }
        aggregateID = newAggregateID
    }

    private func makeFile(url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
        ]
        do {
            return try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }
    }

    /// `stateLock` must be held by the caller.
    private func installIOProc(format: AVAudioFormat, generation: UInt64) throws {
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            [weak self] _, inInputData, _, _, _ in
            guard let self, self.stateLock.try() else { return }
            defer { self.stateLock.unlock() }
            guard self.recording,
                  self.generation == generation,
                  let file = self.file else { return }
            if self.capturedFirstBufferAt == nil {
                self.capturedFirstBufferAt = Date()
            }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                bufferListNoCopy: inInputData,
                deallocator: nil
            ) else { return }
            do {
                try self.progress.write(frames: Int64(buffer.frameLength)) {
                    try file.write(from: buffer)
                }
            } catch {
                FileHandle.standardError.write(Data("system track write failed: \(error)\n".utf8))
            }
        }
        guard status == noErr, let procID else { throw RecorderError.ioProcCreationFailed(status) }

        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw RecorderError.deviceStartFailed(status) }
    }

    /// `stateLock` must be held by the caller.
    private func cleanup() {
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        file = nil
    }
}

extension SystemAudioRecorder {
    /// Mutated under the recorder's state lock. Audio can arrive while the
    /// writer fails, so only a completed write advances file progress.
    struct WriteProgress {
        private var lastBufferAt: ContinuousClock.Instant?
        private var lastWriteAt: ContinuousClock.Instant?
        private var firstFailedWriteAt: ContinuousClock.Instant?
        private var framesWritten: Int64 = 0

        mutating func write(
            frames: Int64,
            now: ContinuousClock.Instant = .now,
            using writer: () throws -> Void
        ) throws {
            lastBufferAt = now
            do {
                try writer()
            } catch {
                firstFailedWriteAt = firstFailedWriteAt ?? now
                throw error
            }
            lastWriteAt = now
            firstFailedWriteAt = nil
            framesWritten += frames
        }

        func status(
            recording: Bool,
            sampleRate: Double,
            now: ContinuousClock.Instant = .now
        ) -> TrackStatus {
            let writeStalledSince = firstFailedWriteAt.map { lastWriteAt ?? $0 }
            return TrackStatus(
                device: nil,
                captured: sampleRate > 0 ? Double(framesWritten) / sampleRate : 0,
                lastBufferAt: recording ? lastBufferAt : nil,
                writeStalledSince: recording ? writeStalledSince : nil,
                now: now
            )
        }
    }
}
