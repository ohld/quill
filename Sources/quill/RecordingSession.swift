import Foundation

/// What one track is doing right now, for the menu.
struct TrackStatus: Equatable {
    /// A track with no buffer for this long is shown as "no audio".
    static let liveWindow: TimeInterval = 3

    var device: String?
    var captured: TimeInterval
    var live: Bool

    /// "Microphone: ● AirPods Pro · 12:34" / "System audio: no audio · 0:07".
    func line(_ label: String) -> String {
        let parts = [live ? "●" : "no audio", device, Self.duration(captured)].compactMap { $0 }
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
