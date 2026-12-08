import AppKit
import ApplicationServices
import AVFoundation
import XCTest
@testable import Dictate_Anywhere

/// Opt-in benchmark using the app's microphone lifecycle and actual TextEdit delivery.
/// Fixture PCM replaces ambient microphone samples at the capture boundary.
@MainActor
final class NanoLiveLatencyTests: XCTestCase {
    func testStopToPasteInTextEdit() async throws {
        let config = ProcessInfo.processInfo.environment
        guard let shortPath = config["NANO_LIVE_SHORT_AUDIO"], let longPath = config["NANO_LIVE_LONG_AUDIO"] else {
            throw XCTSkip("Set NANO_LIVE_SHORT_AUDIO and NANO_LIVE_LONG_AUDIO for the live benchmark.")
        }
        let short = URL(fileURLWithPath: shortPath)
        let long = URL(fileURLWithPath: longPath)
        let shortCount = try AVAudioFile(forReading: short).length
        let longCount = try AVAudioFile(forReading: long).length
        guard shortCount > 0, shortCount <= Int64(CohereNano.shortSampleLimit),
              longCount > Int64(CohereNano.shortSampleLimit),
              let repetitions = Int(config["NANO_LIVE_REPETITIONS"] ?? "3"), repetitions > 0 else {
            XCTFail("Provide one short and one long 16 kHz fixture and a positive repetition count.")
            return
        }
        let permissions = Permissions()
        await permissions.refresh()
        try XCTSkipUnless(permissions.micGranted, "The benchmark app needs microphone access.")
        try XCTSkipUnless(permissions.accessibilityGranted, "The benchmark app needs Accessibility access to paste into TextEdit.")

        let settings = Settings.shared
        let saved = (settings.engineChoice, settings.parakeetModelChoice, settings.selectedLanguage,
                     settings.selectedMicrophoneUID, settings.transcriptPostProcessingMode,
                     settings.inputSourceAutoSwitchEnabled, settings.muteSystemAudioDuringRecordingEnabled,
                     settings.soundEffectsEnabled, settings.showTextPreview, settings.transcriptHistory)
        defer {
            settings.engineChoice = saved.0
            settings.parakeetModelChoice = saved.1
            settings.selectedLanguage = saved.2
            settings.selectedMicrophoneUID = saved.3
            settings.transcriptPostProcessingMode = saved.4
            settings.inputSourceAutoSwitchEnabled = saved.5
            settings.muteSystemAudioDuringRecordingEnabled = saved.6
            settings.soundEffectsEnabled = saved.7
            settings.showTextPreview = saved.8
            settings.transcriptHistory = saved.9
        }
        settings.engineChoice = .parakeet
        settings.selectedLanguage = .english
        settings.transcriptPostProcessingMode = .none
        settings.inputSourceAutoSwitchEnabled = false
        settings.muteSystemAudioDuringRecordingEnabled = false
        settings.soundEffectsEnabled = false
        settings.showTextPreview = true
        let requestedMicrophone = config["NANO_LIVE_MIC_MATCH"]
        let microphones = AudioDeviceManager.enumerateInputDevices()
        if let requestedMicrophone {
            let microphone = try XCTUnwrap(microphones.first { $0.name.localizedCaseInsensitiveContains(requestedMicrophone) },
                                           "Microphones: \(microphones.map(\.name))")
            settings.selectedMicrophoneUID = microphone.uid
            print("NANO_LIVE microphone=\(microphone.name)")
        } else {
            settings.selectedMicrophoneUID = nil
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("NanoLatency-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let document = directory.appendingPathComponent("NanoLatency-\(UUID().uuidString).txt")
        try "Dictation benchmark\n".write(to: document, atomically: true, encoding: .utf8)
        let textEditURL = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit"))
        let editor = try await NSWorkspace.shared.open([document], withApplicationAt: textEditURL, configuration: .init())

        let state = AppState(permissions: permissions)
        state.parakeetEngine.replayPCMForBenchmark = true

        for repetition in 0..<repetitions {
            let order: [ParakeetModelChoice] = repetition % 2 == 0 ? [.multilingual, .cohereNano] : [.cohereNano, .multilingual]
            for model in order {
                settings.parakeetModelChoice = model
                await state.parakeetEngine.handleSelectedModelChange()
                if model == .cohereNano && !state.parakeetEngine.checkModelOnDisk(for: model) {
                    try await state.parakeetEngine.downloadModel()
                }
                try await state.parakeetEngine.prepare()
                XCTAssertTrue(state.parakeetEngine.isReady)
                for (name, fixture) in [("short", short), ("long", long)] {
                    editor.activate()
                    try await Task.sleep(for: .milliseconds(500))
                    let before = try editorContents(editor, document: document)
                    await state.startDictation(mode: .handsFreeToggle)
                    guard state.status == .recording else {
                        XCTFail("Could not start real capture: \(state.status)")
                        return
                    }
                    do { try await replay(fixture, to: state.parakeetEngine) }
                    catch {
                        await state.cancelDictation()
                        throw error
                    }
                    let started = ContinuousClock.now
                    await state.stopDictation()
                    var after = before
                    for _ in 0..<25 {
                        after = try editorContents(editor, document: document)
                        if after != before { break }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let elapsed = started.duration(to: .now).components
                    guard after.count > before.count else {
                        XCTFail("No actual paste for \(model) / \(name)")
                        await state.shutdown()
                        return
                    }
                    print("NANO_LIVE model=\(model.rawValue) clip=\(name) trial=\(repetition) editor_checked_ms=\(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15) added_chars=\(after.count - before.count)")
                }
            }
        }
        await state.shutdown()
    }

    private func editorContents(_ editor: NSRunningApplication, document: URL) throws -> String {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == editor.processIdentifier else {
            throw NSError(domain: "NanoLatency", code: 1, userInfo: [NSLocalizedDescriptionKey: "TextEdit lost focus."])
        }
        let application = AXUIElementCreateApplication(editor.processIdentifier)
        let window: AXUIElement = try attribute(application, kAXFocusedWindowAttribute)
        let title: String = try attribute(window, kAXTitleAttribute)
        guard title.contains(document.deletingPathExtension().lastPathComponent) else {
            throw NSError(domain: "NanoLatency", code: 2, userInfo: [NSLocalizedDescriptionKey: "The disposable benchmark document is not focused."])
        }
        let entry: AXUIElement = try attribute(application, kAXFocusedUIElementAttribute)
        return try attribute(entry, kAXValueAttribute)
    }

    private func attribute<T>(_ element: AXUIElement, _ key: String) throws -> T {
        var result: CFTypeRef?
        let code = AXUIElementCopyAttributeValue(element, key as CFString, &result)
        guard code == .success, let result = result as? T else {
            throw NSError(domain: "NanoLatency", code: Int(code.rawValue), userInfo: [NSLocalizedDescriptionKey: "Cannot read \(key)."])
        }
        return result
    }

    private func replay(_ url: URL, to engine: ParakeetEngine) async throws {
        let reader = try RecoveryAudioReader(url: url)
        let clock = ContinuousClock()
        let start = clock.now
        var totalSamples = 0
        while let block = try reader.nextSamples(maxSamples: 1_600) {
            totalSamples += block.count
            let when = start.advanced(by: .milliseconds(totalSamples * 1_000 / 16_000))
            try await clock.sleep(until: when)
            engine.appendReplaySamplesForBenchmark(block)
        }
    }
}
