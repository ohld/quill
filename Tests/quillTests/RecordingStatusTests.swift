import Foundation
import QuillObjC
import XCTest
@testable import quill

/// Regressions for 2026-11-16: recording start failed with no error while the
/// call's microphone was a headset macOS did not report as the default input.
final class RecordingStatusTests: XCTestCase {
    func testObjectiveCExceptionBecomesSwiftError() {
        XCTAssertThrowsError(try QuillExceptionCatcher.perform {
            NSException(name: .internalInconsistencyException, reason: "format mismatch").raise()
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("format mismatch"))
        }
        XCTAssertNoThrow(try QuillExceptionCatcher.perform {})
    }

    func testRecordsHeadsetMicThatAnotherAppIsUsing() {
        let builtIn = InputDevices.Candidate(id: 92, isBluetooth: false, usedByOtherProcess: true)
        let airPods = InputDevices.Candidate(id: 137, isBluetooth: true, usedByOtherProcess: true)
        let virtual = InputDevices.Candidate(id: 107, isBluetooth: false, usedByOtherProcess: true)

        // Zoom opened the AirPods mic although the default input is built-in.
        XCTAssertEqual(InputDevices.choose(defaultInput: 92, candidates: [builtIn, airPods]), 137)
        // Nobody uses a headset mic: stay on the default input.
        XCTAssertEqual(InputDevices.choose(defaultInput: 92, candidates: [virtual]), 92)
        XCTAssertEqual(InputDevices.choose(defaultInput: 92, candidates: []), 92)
        XCTAssertNil(InputDevices.choose(defaultInput: nil, candidates: [virtual]))
    }

    func testMenuLinesShowDeviceDurationAndNoAudio() {
        let now = ContinuousClock.now
        let stale = now.advanced(by: .zero - TrackStatus.liveWindow)
        XCTAssertEqual(
            TrackStatus(device: "AirPods Pro", captured: 754, lastBufferAt: now, now: now).line("Microphone"),
            "Microphone: ● AirPods Pro · 12:34"
        )
        XCTAssertEqual(
            TrackStatus(device: "AirPods Pro", captured: 7, lastBufferAt: stale, now: now).line("Microphone"),
            "Microphone: no audio · AirPods Pro · 0:07"
        )
        XCTAssertEqual(
            TrackStatus(device: nil, captured: 3700, lastBufferAt: now, now: now).line("System audio"),
            "System audio: ● 1:01:40"
        )
        XCTAssertEqual(
            TrackStatus(device: nil, captured: 0, lastBufferAt: nil, now: now).line("System audio"),
            "System audio: no audio · 0:00"
        )
    }
}

final class TrackStallWarningsTests: XCTestCase {
    private let start = ContinuousClock.now

    func testStartupWaitsForFirstBufferAndFullLivenessWindow() {
        var warnings = TrackStallWarnings()
        let waiting = status(lastBuffer: nil, tick: .zero)
        XCTAssertNil(warnings.update(mic: waiting, system: waiting))

        let stillWaiting = status(lastBuffer: nil, tick: .seconds(10))
        XCTAssertNil(warnings.update(mic: stillWaiting, system: stillWaiting))

        let insideWindow = TrackStatus.liveWindow - .milliseconds(1)
        let live = status(lastBuffer: .zero, tick: insideWindow)
        XCTAssertTrue(live.live)
        XCTAssertNil(warnings.update(mic: live, system: waiting))

        let stale = status(lastBuffer: .zero, tick: TrackStatus.liveWindow)
        XCTAssertFalse(stale.live)
        XCTAssertEqual(warnings.update(mic: stale, system: waiting), .mic)
    }

    func testMicrophoneAndSystemWarnIndependentlyAndOnlyOncePerStall() {
        var warnings = TrackStallWarnings()
        let micStale = status(lastBuffer: .zero, tick: .seconds(3))
        let systemLive = status(lastBuffer: .seconds(1), tick: .seconds(3))
        XCTAssertEqual(warnings.update(mic: micStale, system: systemLive), .mic)
        XCTAssertNil(warnings.update(mic: micStale, system: systemLive))

        let systemStale = status(lastBuffer: .seconds(1), tick: .seconds(4))
        XCTAssertEqual(warnings.update(mic: micStale, system: systemStale), .system)

        let micStillStale = status(lastBuffer: .zero, tick: .seconds(5))
        let systemStillStale = status(lastBuffer: .seconds(1), tick: .seconds(5))
        XCTAssertNil(warnings.update(mic: micStillStale, system: systemStillStale))

        var systemOnly = TrackStallWarnings()
        let micLive = status(lastBuffer: .seconds(4), tick: .seconds(4))
        XCTAssertEqual(systemOnly.update(mic: micLive, system: systemStale), .system)
    }

    func testSimultaneousStallsAndRecoveryThenAnotherStall() {
        var warnings = TrackStallWarnings()
        let stale = status(lastBuffer: .zero, tick: .seconds(3))
        XCTAssertEqual(warnings.update(mic: stale, system: stale), .both)
        XCTAssertNil(warnings.update(mic: stale, system: stale))

        let recovered = status(lastBuffer: .seconds(4), tick: .seconds(4))
        XCTAssertNil(warnings.update(mic: recovered, system: stale))

        let stalledAgain = status(lastBuffer: .seconds(4), tick: .seconds(7))
        XCTAssertEqual(warnings.update(mic: stalledAgain, system: stale), .mic)
        XCTAssertNil(warnings.update(mic: stalledAgain, system: stale))
    }

    func testBufferBetweenTicksCanEndAStall() {
        var warnings = TrackStallWarnings()
        let stale = status(lastBuffer: .zero, tick: .seconds(3))
        XCTAssertEqual(warnings.update(mic: stale, system: nil), .mic)

        let newStale = status(lastBuffer: .seconds(4), tick: .seconds(7))
        XCTAssertEqual(warnings.update(mic: newStale, system: nil), .mic)
        XCTAssertNil(warnings.update(mic: newStale, system: nil))
    }

    func testStopClearsWarningsForTheNextSession() {
        var warnings = TrackStallWarnings()
        let stale = status(lastBuffer: .zero, tick: .seconds(3))
        XCTAssertEqual(warnings.update(mic: stale, system: stale), .both)
        XCTAssertNil(warnings.update(mic: nil, system: nil))
        XCTAssertEqual(warnings.update(mic: stale, system: stale), .both)
    }

    func testFreshBuffersKeepBothTracksHealthyRegardlessOfCapturedDuration() {
        var warnings = TrackStallWarnings()
        for seconds in 0...10 {
            let live = status(lastBuffer: .seconds(seconds), tick: .seconds(seconds))
            XCTAssertTrue(live.live)
            XCTAssertNil(warnings.update(mic: live, system: live))
        }
    }

    private func status(lastBuffer: Duration?, tick: Duration) -> TrackStatus {
        TrackStatus(
            device: nil,
            captured: 0,
            lastBufferAt: lastBuffer.map { start.advanced(by: $0) },
            now: start.advanced(by: tick)
        )
    }
}
