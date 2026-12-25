import Foundation

/// What one track is doing right now, for the menu.
struct TrackStatus: Equatable {
    /// A track with no progress for this long is shown as stalled.
    static let liveWindow: Duration = .seconds(3)

    let device: String?
    let captured: TimeInterval
    let writeStalled: Bool
    let stalledSince: ContinuousClock.Instant?
    let live: Bool

    init(
        device: String?,
        captured: TimeInterval,
        lastBufferAt: ContinuousClock.Instant?,
        writeStalledSince: ContinuousClock.Instant? = nil,
        now: ContinuousClock.Instant = .now
    ) {
        self.device = device
        self.captured = captured
        let stalledWrite = writeStalledSince.flatMap { progress in
            progress.duration(to: now) >= Self.liveWindow ? progress : nil
        }
        let stalledBuffer = lastBufferAt.flatMap { arrival in
            arrival.duration(to: now) >= Self.liveWindow ? arrival : nil
        }
        writeStalled = stalledWrite != nil
        stalledSince = stalledWrite ?? stalledBuffer
        live = lastBufferAt != nil && stalledSince == nil
    }

    /// "Microphone: ● AirPods Pro · 12:34" / "System audio: no audio · 0:07".
    func line(_ label: String) -> String {
        let activity = writeStalled ? "write failed" : (live ? "●" : "no audio")
        let parts = [activity, device, Self.duration(captured)].compactMap { $0 }
        return "\(label): " + parts.joined(separator: " · ").replacingOccurrences(of: "● · ", with: "● ")
    }

    static func duration(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}

struct TrackStallWarnings {
    enum Tracks: Equatable {
        case mic, system, both
    }

    private var warnedMicSince: ContinuousClock.Instant?
    private var warnedSystemSince: ContinuousClock.Instant?

    /// New progress ends the previous stall, even if it came and went
    /// between two ticks. Nil statuses clear the warnings when recording stops.
    mutating func update(mic: TrackStatus?, system: TrackStatus?) -> Tracks? {
        let micStall = mic?.stalledSince
        let systemStall = system?.stalledSince
        let warnMic = micStall != nil && micStall != warnedMicSince
        let warnSystem = systemStall != nil && systemStall != warnedSystemSince
        warnedMicSince = micStall
        warnedSystemSince = systemStall

        switch (warnMic, warnSystem) {
        case (true, true): return .both
        case (true, false): return .mic
        case (false, true): return .system
        case (false, false): return nil
        }
    }
}

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic = you, system = them) plus a meta.json written on clean stop. Tracks
/// are separate on purpose — whisper does better on clean single-source audio,
/// and two tracks give free two-party diarization. Always stop cleanly so
/// AVAudioFile can finalize the AAC-in-CAF packet table.
final class RecordingSession {
    let dir: URL
    let startedAt = Date()

    private let config: AppConfig
    private let mic = MicRecorder()
    private let system = SystemAudioRecorder()

    var micStatus: TrackStatus { mic.status }
    var systemStatus: TrackStatus { system.status }

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (yyyy.MM.dd-HHmm, suffixed on
    /// collision) without starting capture yet.
    init(config: AppConfig) throws {
        self.config = config
        let base = Self.folderFormat.string(from: startedAt)
        var candidate = config.recordingsRoot.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = config.recordingsRoot.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate
    }

    /// Start both tracks. System audio is the track a session cannot do
    /// without, so only its failure throws. A mic that cannot start is
    /// returned for display while the recorder keeps retrying.
    func start() throws -> Error? {
        try system.start(writingTo: dir.appendingPathComponent("system.caf"))
        return mic.start(
            writingTo: dir.appendingPathComponent("mic.caf"),
            voiceProcessing: config.micVoiceProcessing
        )
    }

    /// Stop whatever started, without publishing the session.
    func cancel() {
        mic.stop()
        system.stop()
    }

    /// Stop both tracks, then atomically publish meta.json as the finalized
    /// session marker. Audio is always closed even when metadata cannot be
    /// written; callers must surface the error and must not enqueue the
    /// incomplete session for transcription.
    func stop() throws {
        mic.stop()
        system.stop()

        let ended = Date()
        let metadata = RecordingMetadata.finalized(
            startedAt: startedAt,
            endedAt: ended,
            firstBufferAt: [
                .mic: mic.firstBufferAt ?? startedAt,
                .system: system.firstBufferAt ?? startedAt,
            ]
        )
        try metadata.write(to: dir)
    }
}
