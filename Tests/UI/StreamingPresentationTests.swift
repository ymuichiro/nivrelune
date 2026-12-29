import AppKit
import SwiftUI
import XCTest
@testable import NivreluneUI

final class StreamingPresentationTests: XCTestCase {
    func testOperationAndBusyConditions() {
        func state(streaming: Bool = false, registration: Bool = false, preparing: Bool = false,
                   comparing: Bool = false, playback: Bool = false, updating: Bool = false) -> StreamingPresentation {
            StreamingPresentation(streaming: streaming, registrationBusy: registration,
                                  registrationPreparing: preparing, comparisonBusy: comparing,
                                  comparisonPlaying: playback, updateReserved: updating)
        }
        XCTAssertEqual(state().action, .start)
        XCTAssertTrue(state().isEnabled)
        XCTAssertEqual(state(streaming: true).action, .stop)
        XCTAssertTrue(state(streaming: true).isEnabled)
        for presentation in [state(registration: true), state(preparing: true), state(comparing: true),
                             state(playback: true), state(updating: true)] {
            XCTAssertFalse(presentation.isEnabled)
            XCTAssertEqual(presentation.action, .start)
        }
    }

    func testStatusKeepsSilenceAndOriginalAudioWarningsDistinct() {
        let stopped: MicStatus = MicStatus(error: nil, streaming: false, separating: false, recovering: false)
        let bypass: MicStatus = MicStatus(error: nil, streaming: true, separating: false, recovering: false)
        let recovery: MicStatus = MicStatus(error: nil, streaming: true, separating: false, recovering: true)
        let live: MicStatus = MicStatus(error: nil, streaming: true, separating: true, recovering: false)
        let failed: MicStatus = MicStatus(error: "Device unavailable", streaming: false, separating: false, recovering: false)
        XCTAssertEqual(stopped, .stopped)
        XCTAssertEqual(stopped.outputMessage(backend: nil), "音声処理を開始するまで仮想マイクは無音です。")
        XCTAssertEqual(bypass, .off)
        XCTAssertEqual(bypass.outputMessage(backend: nil), "周囲の声も届きます")
        XCTAssertEqual(recovery, .recovering)
        XCTAssertEqual(recovery.outputMessage(backend: "CPU"), "原音を出力しています。周囲の声も届きます。")
        XCTAssertEqual(live, .on)
        XCTAssertEqual(live.outputMessage(backend: "CPU"), "登録した声を分離しています · CPU")
        XCTAssertEqual(failed, .unavailable)
        XCTAssertNil(failed.outputMessage(backend: nil))
        let transition: MicPresentation = MicPresentation(error: nil, streaming: true, separating: true,
                                                           recovering: true, backend: "CPU")
        XCTAssertEqual(transition.status, .on)
        XCTAssertEqual(transition.outputMessage, "原音を出力しています。周囲の声も届きます。")
        XCTAssertFalse(transition.outputEmphasized)
    }

    @MainActor
    func testOffscreenPrimaryControlAndStatusAppearance() async throws {
        let application: NSApplication = .shared
        XCTAssertFalse(application.isActive)
        let states: [(String, MicStatus, StreamingPresentation)] = [
            ("stopped", .stopped, presentation(streaming: false)),
            ("separating", .on, presentation(streaming: true)),
            ("recovering", .recovering, presentation(streaming: true)),
            ("bypass", .off, presentation(streaming: true)),
            ("error", .unavailable, presentation(streaming: false)),
            ("busy", .stopped, presentation(streaming: false, busy: true)),
        ]
        let appearances: [(String, NSAppearance.Name, Bool)] = [
            ("light", .aqua, false), ("dark", .darkAqua, false),
            ("high-light", .aqua, true), ("high-dark", .darkAqua, true),
        ]
        for (state, status, projection) in states {
            for (name, appearance, highContrast) in appearances {
                try render(status: status, projection: projection, name: "\(state)-\(name)",
                           appearance: appearance, highContrast: highContrast)
            }
        }
    }

    private func presentation(streaming: Bool, busy: Bool = false) -> StreamingPresentation {
        StreamingPresentation(streaming: streaming, registrationBusy: busy, registrationPreparing: false,
                              comparisonBusy: false, comparisonPlaying: false, updateReserved: false)
    }

    @MainActor
    private func render(status: MicStatus, projection: StreamingPresentation, name: String,
                        appearance: NSAppearance.Name, highContrast: Bool) throws {
        let rect: NSRect = NSRect(x: 0, y: 0, width: 384, height: 160)
        let window: NSWindow = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        let resolved: NSAppearance = try XCTUnwrap(NSAppearance(named: appearance))
        let mic: MicPresentation = MicPresentation(error: status == .unavailable ? "Device unavailable" : nil,
            streaming: projection.action == .stop, separating: status == .on, recovering: status == .recovering,
            backend: status == .on ? "CPU" : nil)
        let content = VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Nivrelune Mic").font(.headline)
                Spacer()
                StreamingActionButton(presentation: projection) { XCTFail("Rendering must never activate an audio action") }
            }
            MicStatusLabel(status: mic.status)
            if let message: String = mic.outputMessage {
                Text(message).font(.callout.weight(mic.outputEmphasized ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: rect.width, height: rect.height)
        .environment(\.appearsActive, true)
        // Set the fixture's contrast environment locally, without altering macOS accessibility settings.
        .environment(\._colorSchemeContrast, highContrast ? .increased : .standard)
        .background(Color(nsColor: .windowBackgroundColor))
        let hosting: NSHostingView = NSHostingView(rootView: content)
        window.appearance = resolved
        hosting.appearance = resolved
        hosting.frame = rect
        window.contentView = hosting
        defer { window.contentView = nil }
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(window.isMainWindow)
        XCTAssertFalse(NSApplication.shared.isActive)
        XCTAssertEqual(hosting.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance)
        let bitmap: NSBitmapImageRep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: rect))
        hosting.cacheDisplay(in: rect, to: bitmap)
        let png: Data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1_000)
        let background: NSColor = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide - 2, y: bitmap.pixelsHigh - 2))
        XCTAssertGreaterThan(background.alphaComponent, 0.99)
        if let directory: String = ProcessInfo.processInfo.environment["NL_UI_IMAGES"] {
            let output: URL = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("\(name).png")
            try png.write(to: output)
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(NSApplication.shared.isActive)
    }
}
