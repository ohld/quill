import AppKit
import XCTest
@testable import quill

@MainActor
final class RecordingWarningRegressionTests: XCTestCase {
    func testContinuingSystemCallbacksWarnWhenTheWriterKeepsThrowing() throws {
        let start = ContinuousClock.now
        var progress = SystemAudioRecorder.WriteProgress()
        var warnings = TrackStallWarnings()
        try progress.write(frames: 48_000, now: start) {}
        XCTAssertTrue(progress.status(recording: true, sampleRate: 48_000, now: start).live)

        for second in 1...5 {
            let now = start.advanced(by: .seconds(second))
            XCTAssertThrowsError(try progress.write(frames: 48_000, now: now) {
                throw POSIXError(.ENOSPC)
            })
            let status = progress.status(recording: true, sampleRate: 48_000, now: now)
            XCTAssertEqual(status.captured, 1)
            XCTAssertEqual(status.live, second < 3)
            XCTAssertEqual(status.writeStalled, second >= 3)
            XCTAssertEqual(warnings.update(mic: nil, system: status), second == 3 ? .system : nil)
            if second == 3 {
                XCTAssertEqual(status.line("System audio"), "System audio: write failed · 0:01")
            }
        }

        let recovery = start.advanced(by: .seconds(6))
        try progress.write(frames: 48_000, now: recovery) {}
        let recovered = progress.status(recording: true, sampleRate: 48_000, now: recovery)
        XCTAssertTrue(recovered.live)
        XCTAssertEqual(recovered.captured, 2)
        XCTAssertNil(warnings.update(mic: nil, system: recovered))

        let silent = progress.status(
            recording: true,
            sampleRate: 48_000,
            now: recovery.advanced(by: TrackStatus.liveWindow)
        )
        XCTAssertEqual(silent.line("System audio"), "System audio: no audio · 0:02")
        XCTAssertEqual(warnings.update(mic: nil, system: silent), .system)
    }

    func testSystemWriteFailureCanWarnBeforeAnyWriteSucceeds() {
        let start = ContinuousClock.now
        var progress = SystemAudioRecorder.WriteProgress()
        var warnings = TrackStallWarnings()
        let waiting = progress.status(recording: true, sampleRate: 48_000, now: start)
        XCTAssertNil(warnings.update(mic: nil, system: waiting))

        for offset in [Duration.zero, TrackStatus.liveWindow] {
            let now = start.advanced(by: offset)
            XCTAssertThrowsError(try progress.write(frames: 48_000, now: now) {
                throw POSIXError(.ENOSPC)
            })
            let status = progress.status(recording: true, sampleRate: 48_000, now: now)
            XCTAssertEqual(status.captured, 0)
            XCTAssertEqual(warnings.update(mic: nil, system: status), offset == .zero ? nil : .system)
        }
    }

    func testStallDuringMenuTrackingIsShownEvenAfterRecovery() {
        _ = NSApplication.shared
        let popover = TestPopover()
        let tray = MenuBarController(statusItem: nil, popover: popover, popoverAnchor: NSView())
        let menu = NSMenu()
        let start = ContinuousClock.now
        let tick = start.advanced(by: TrackStatus.liveWindow)
        let stale = TrackStatus(device: nil, captured: 1, lastBufferAt: start, now: tick)
        let live = TrackStatus(device: nil, captured: 2, lastBufferAt: tick, now: tick)
        tray.menuWillOpen(menu)

        let timer = AppController.scheduleRecordingTick {
            XCTAssertEqual(RunLoop.current.currentMode, .eventTracking)
            tray.updateSources(mic: stale, system: live)
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        defer { timer.invalidate() }
        timer.fireDate = Date()
        let eventTracking = CFRunLoopMode(rawValue: RunLoop.Mode.eventTracking.rawValue as CFString)
        CFRunLoopRunInMode(eventTracking, 1, false)

        XCTAssertEqual(popover.showCount, 0)
        let recovery = tick.advanced(by: .seconds(1))
        let recovered = TrackStatus(device: nil, captured: 3, lastBufferAt: recovery, now: recovery)
        tray.updateSources(mic: recovered, system: recovered)
        tray.menuDidClose(menu)
        XCTAssertEqual(popover.showCount, 1)
        XCTAssertEqual(popover.labels, ["Прервался захват звука", "Микрофон"])
        tray.updateSources(mic: recovered, system: recovered)
        XCTAssertEqual(popover.showCount, 1)
    }

    func testStallWarningPreservesTheCallEndStopAction() throws {
        _ = NSApplication.shared
        let popover = TestPopover()
        let tray = MenuBarController(statusItem: nil, popover: popover, popoverAnchor: NSView())
        var stops = 0
        tray.showCallStopSuggestion(platform: .zoom) {
            stops += 1
            tray.updateSources(mic: nil, system: nil)
        }
        let prompt = try XCTUnwrap(popover.contentViewController)

        let now = ContinuousClock.now
        let lastWrite = now.advanced(by: .zero - TrackStatus.liveWindow)
        let system = TrackStatus(
            device: nil, captured: 1, lastBufferAt: now, writeStalledSince: lastWrite, now: now
        )
        tray.updateSources(mic: nil, system: system)

        XCTAssertTrue(popover.isShown)
        XCTAssertTrue(popover.contentViewController === prompt)
        XCTAssertEqual(popover.showCount, 1)
        XCTAssertEqual(popover.labels, [
            "Zoom, похоже, завершён",
            "Прервался захват звука\nСистемный звук (ошибка записи)"
        ])
        let stop = try XCTUnwrap(popover.controls.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(stop.title, "Остановить и расшифровать")
        stop.performClick(nil)
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(popover.isShown)
    }
}

/// Uses real AppKit content and target/action without a WindowServer anchor.
@MainActor
private final class TestPopover: NSPopover {
    private var showing = false
    private(set) var showCount = 0

    override var isShown: Bool { showing }

    override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
        showing = true
        showCount += 1
    }

    override func performClose(_ sender: Any?) {
        showing = false
    }

    var controls: [NSView] {
        contentViewController?.view.subviews.compactMap { $0 as? NSStackView }.first?.arrangedSubviews ?? []
    }

    var labels: [String] {
        controls.compactMap { ($0 as? NSTextField)?.stringValue }
    }
}
