import XCTest
import AppKit
import AVFoundation
import CoreAudio
import SwiftUI
import AudioBridge
@testable import SoundChannels

final class AudioRouteTests: XCTestCase {
    func testRaisingAnActiveCallKeepsItsNativePlayback() {
        let initial = 0.53
        XCTAssertTrue(AppSetting(volume: initial).keepsNativePlayback(initialVolume: initial, duringCall: true))
        XCTAssertTrue(AppSetting(volume: 1).keepsNativePlayback(initialVolume: initial, duringCall: true))
        XCTAssertFalse(AppSetting(volume: 1).keepsNativePlayback(initialVolume: initial, duringCall: false))
        XCTAssertFalse(AppSetting(volume: 0.4).keepsNativePlayback(initialVolume: initial, duringCall: true))
        XCTAssertFalse(AppSetting(volume: 1, muted: true).keepsNativePlayback(initialVolume: initial, duringCall: true))
        XCTAssertFalse(AppSetting(volume: 1, outputUID: "usb").keepsNativePlayback(initialVolume: initial, duringCall: true))
    }

    func testVolumeToleranceKeepsNativePlaybackNearInitialOrUnity() {
        XCTAssertTrue(AppSetting(volume: 0.997).keepsNativePlayback(initialVolume: 1, duringCall: true))
        XCTAssertTrue(AppSetting(volume: 0.503).keepsNativePlayback(initialVolume: 0.5, duringCall: false))
        XCTAssertFalse(AppSetting(volume: 0.98).keepsNativePlayback(initialVolume: 1, duringCall: true))
    }

    func testCallDetectionDistinguishesActiveCallFromInputOnlyApp() {
        let silentCall = AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil,
                                          processes: [10], playing: false, usingInput: true,
                                          nativeOutputUIDs: ["BuiltInSpeakerDevice"])
        let activeCall = AudioApplication(id: "com.tencent.meeting", name: "腾讯会议", icon: nil,
                                          processes: [11], playing: true, usingInput: true,
                                          nativeOutputUIDs: [])
        let dictationOnly = AudioApplication(id: "com.example.dictation", name: "听写", icon: nil,
                                             processes: [12], playing: false, usingInput: true,
                                             nativeOutputUIDs: [])
        XCTAssertTrue(silentCall.isCallActive)
        XCTAssertTrue(activeCall.isCallActive)
        XCTAssertFalse(dictationOnly.isCallActive)
    }

    @MainActor
    func testCallProtectionPersistenceAndOutputFiltering() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AudioModel(defaults: defaults, startMonitoring: false)
        XCTAssertFalse(model.callProtection)
        model.setCallProtection(true)
        XCTAssertTrue(model.callProtection)

        let reloaded = AudioModel(defaults: defaults, startMonitoring: false)
        XCTAssertTrue(reloaded.callProtection)

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let usb = OutputDevice(id: 101, uid: "usb", name: "USB 耳机", isBuiltIn: false, isBluetooth: false)
        let bluetooth = OutputDevice(id: 102, uid: "bt", name: "蓝牙耳机", isBuiltIn: false, isBluetooth: true)
        let call = AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil,
                                    processes: [1], playing: false, usingInput: true,
                                    nativeOutputUIDs: [usb.uid])
        let media = AudioApplication(id: "com.google.Chrome", name: "Chrome", icon: nil,
                                     processes: [2], playing: true)

        reloaded.configureTestState(devices: [speaker, usb, bluetooth],
                                    applications: [call, media],
                                    defaultOutput: usb.id,
                                    independent: true)
        XCTAssertEqual(reloaded.protectedCallOutput()?.uid, usb.uid)
        XCTAssertEqual(reloaded.expectedTapOutputUID(for: call, on: usb), usb.uid)
        XCTAssertNil(reloaded.expectedTapOutputUID(for: media, on: usb))
        XCTAssertTrue(reloaded.isCallProtectedMedia(media))

        let btCall = AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil,
                                      processes: [1], playing: true, usingInput: true,
                                      nativeOutputUIDs: [bluetooth.uid])
        reloaded.configureTestState(devices: [speaker, usb, bluetooth],
                                    applications: [btCall, media],
                                    defaultOutput: bluetooth.id,
                                    independent: true)
        XCTAssertTrue(reloaded.defaultOutputIsBluetooth)
        XCTAssertNil(reloaded.protectedCallOutput())
        XCTAssertFalse(reloaded.isCallProtectedMedia(media))
    }

    @MainActor
    func testDualChannelClassificationAndManualOverride() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let call = AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil,
                                    processes: [1], playing: true, usingInput: true,
                                    nativeOutputUIDs: [speaker.uid])
        let media = AudioApplication(id: "com.google.Chrome", name: "Chrome", icon: nil,
                                     processes: [2], playing: true)
        let listenOnlyMeeting = AudioApplication(id: "com.tencent.meeting", name: "腾讯会议", icon: nil,
                                                 processes: [3], playing: true, usingInput: false)

        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.configureTestState(devices: [speaker],
                                 applications: [call, media, listenOnlyMeeting],
                                 defaultOutput: speaker.id,
                                 mode: .channels,
                                 initialVolume: 0.6)

        XCTAssertEqual(model.channel(for: call), .call)
        XCTAssertEqual(model.channel(for: media), .media)
        XCTAssertEqual(model.channel(for: listenOnlyMeeting), .media)
        XCTAssertEqual(model.applications(in: .call).map(\.id), [call.id])
        XCTAssertEqual(model.applications(in: .media).map(\.id), [media.id, listenOnlyMeeting.id])

        model.setChannelVolume(.call, 0.8)
        model.setChannelVolume(.media, 0.3)
        model.setChannelMuted(.media)
        XCTAssertEqual(model.effectiveSetting(for: call).volume, 0.8, accuracy: 0.001)
        XCTAssertEqual(model.effectiveSetting(for: media).volume, 0.3, accuracy: 0.001)
        XCTAssertTrue(model.effectiveSetting(for: media).muted)
        XCTAssertEqual(model.effectiveSetting(for: listenOnlyMeeting).effectiveVolume, 0, accuracy: 0.001)

        model.setChannelOverride(listenOnlyMeeting, to: .call)
        XCTAssertEqual(model.channel(for: listenOnlyMeeting), .call)
        XCTAssertEqual(model.channelOverrides[listenOnlyMeeting.id], .call)
        XCTAssertEqual(model.effectiveSetting(for: listenOnlyMeeting).volume, 0.8, accuracy: 0.001)
        XCTAssertFalse(model.effectiveSetting(for: listenOnlyMeeting).muted)

        // Setting back to the automatic channel clears the override entry.
        model.setChannelOverride(listenOnlyMeeting, to: .media)
        XCTAssertNil(model.channelOverrides[listenOnlyMeeting.id])
        XCTAssertEqual(model.channel(for: listenOnlyMeeting), .media)

        model.setChannelOverride(media, to: .call)
        model.setChannelOverride(call, to: .media)
        XCTAssertEqual(model.channelOverrides.count, 2)
        model.clearChannelOverrides()
        XCTAssertTrue(model.channelOverrides.isEmpty)
        XCTAssertEqual(model.channel(for: call), .call)
        XCTAssertEqual(model.channel(for: media), .media)
    }

    @MainActor
    func testDualChannelNativePlaybackAndCallProtection() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let usb = OutputDevice(id: 101, uid: "usb", name: "USB 耳机", isBuiltIn: false, isBluetooth: false)
        let call = AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil,
                                    processes: [1], playing: false, usingInput: true,
                                    nativeOutputUIDs: [speaker.uid])
        let media = AudioApplication(id: "com.google.Chrome", name: "Chrome", icon: nil,
                                     processes: [2], playing: true)
        let manualCallApp = AudioApplication(id: "com.tencent.meeting", name: "腾讯会议", icon: nil,
                                             processes: [3], playing: true, usingInput: false)

        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.setCallProtection(true)
        model.configureTestState(devices: [speaker, usb],
                                 applications: [call, media, manualCallApp],
                                 defaultOutput: speaker.id,
                                 mode: .channels,
                                 initialVolume: 0.5)

        XCTAssertTrue(model.isNative(call))
        XCTAssertTrue(model.isNative(media))
        XCTAssertEqual(model.protectedCallOutput()?.uid, speaker.uid)
        XCTAssertTrue(model.isCallProtectedMedia(media))

        model.setChannelVolume(.media, 0.25)
        XCTAssertTrue(model.isNative(call))
        XCTAssertFalse(model.isNative(media))

        // Raising the call channel keeps a real mic call native, but not a manually-assigned non-mic app.
        model.setChannelOverride(manualCallApp, to: .call)
        model.setChannelVolume(.call, 0.9)
        XCTAssertTrue(model.isNative(call))
        XCTAssertFalse(model.isNative(manualCallApp))

        model.setChannelMuted(.media)
        XCTAssertEqual(model.effectiveSetting(for: media).effectiveVolume, 0, accuracy: 0.001)
        XCTAssertFalse(model.isNative(media))

        // Routing media to a different output bypasses call protection on the default output.
        model.setChannelOutput(.media, usb.uid)
        XCTAssertFalse(model.isCallProtectedMedia(media))
    }

    @MainActor
    func testModeTransitionFromChannelsToPerAppPreservesActiveLevels() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let call = AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil,
                                    processes: [1], playing: true, usingInput: true,
                                    nativeOutputUIDs: [speaker.uid])
        let media = AudioApplication(id: "com.google.Chrome", name: "Chrome", icon: nil,
                                     processes: [2], playing: true)

        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.configureTestState(devices: [speaker],
                                 applications: [call, media],
                                 defaultOutput: speaker.id,
                                 mode: .channels,
                                 initialVolume: 0.5)

        model.setChannelVolume(.media, 0.2)
        model.setChannelMuted(.media)
        model.setMode(.perApp)

        XCTAssertEqual(model.mode, .perApp)
        // Untouched call stays at the baseline native setting.
        XCTAssertTrue(model.isNative(call))
        XCTAssertEqual(model.setting(call.id).volume, 0.5, accuracy: 0.001)
        // Customized media carries over its volume and mute state.
        XCTAssertFalse(model.isNative(media))
        XCTAssertEqual(model.setting(media.id).volume, 0.2, accuracy: 0.001)
        XCTAssertTrue(model.setting(media.id).muted)

        // Switching back to channels restores channel control.
        model.setMode(.channels)
        XCTAssertEqual(model.mode, .channels)
        XCTAssertEqual(model.effectiveSetting(for: media).volume, 0.2, accuracy: 0.001)
        XCTAssertTrue(model.effectiveSetting(for: media).muted)
        XCTAssertEqual(model.effectiveSetting(for: call).volume, 0.5, accuracy: 0.001)
    }

    @MainActor
    func testControlModeTitlesAndLocalization() {
        XCTAssertEqual(ControlMode.global.title, "全局")
        XCTAssertEqual(ControlMode.channels.title, "标准")
        XCTAssertEqual(ControlMode.perApp.title, "高级")

        let zh = AppStrings(language: .zhHans)
        XCTAssertEqual(zh.modeTitle(.global), "全局")
        XCTAssertEqual(zh.modeTitle(.channels), "标准")
        XCTAssertEqual(zh.modeTitle(.perApp), "高级")
        XCTAssertEqual(zh.channelTitle(.call), "通话")
        XCTAssertEqual(zh.channelTitle(.media), "媒体")

        let en = AppStrings(language: .en)
        XCTAssertEqual(en.modeTitle(.global), "Global")
        XCTAssertEqual(en.modeTitle(.channels), "Standard")
        XCTAssertEqual(en.modeTitle(.perApp), "Advanced")
        XCTAssertEqual(en.channelTitle(.call), "Call")
        XCTAssertEqual(en.channelTitle(.media), "Media")
    }

    @MainActor
    func testPreferencesPersistenceStartupModeAndReset() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults, applySystemEffects: false)
        XCTAssertEqual(prefs.language, .system)
        XCTAssertEqual(prefs.appearance, .system)
        XCTAssertEqual(prefs.skin, .classicBlue)
        XCTAssertEqual(prefs.menuBarIcon, .speaker)
        XCTAssertFalse(prefs.showMenuBarVolume)
        XCTAssertEqual(prefs.startupMode, .global)
        XCTAssertTrue(prefs.showOutputPicker)
        XCTAssertEqual(prefs.initialControlMode, .global)

        prefs.setLanguage(.en)
        prefs.setAppearance(.dark)
        prefs.setSkin(.auroraTeal)
        prefs.setMenuBarIcon(.waveform)
        prefs.setShowMenuBarVolume(true)
        prefs.setShowOutputPicker(false)
        prefs.setStartupMode(.standard)
        XCTAssertEqual(prefs.initialControlMode, .channels)

        prefs.recordUserSelectedMode(.perApp)
        prefs.setStartupMode(.rememberLast)
        XCTAssertEqual(prefs.initialControlMode, .perApp)

        let reloaded = AppPreferences(defaults: defaults, applySystemEffects: false)
        XCTAssertEqual(reloaded.language, .en)
        XCTAssertEqual(reloaded.appearance, .dark)
        XCTAssertEqual(reloaded.skin, .auroraTeal)
        XCTAssertEqual(reloaded.menuBarIcon, .waveform)
        XCTAssertTrue(reloaded.showMenuBarVolume)
        XCTAssertFalse(reloaded.showOutputPicker)
        XCTAssertEqual(reloaded.startupMode, .rememberLast)
        XCTAssertEqual(reloaded.lastSelectedMode, .perApp)
        XCTAssertEqual(reloaded.initialControlMode, .perApp)

        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.language, .system)
        XCTAssertEqual(reloaded.appearance, .system)
        XCTAssertEqual(reloaded.skin, .classicBlue)
        XCTAssertEqual(reloaded.menuBarIcon, .speaker)
        XCTAssertFalse(reloaded.showMenuBarVolume)
        XCTAssertTrue(reloaded.showOutputPicker)
        XCTAssertEqual(reloaded.startupMode, .global)
        XCTAssertEqual(reloaded.lastSelectedMode, .global)
        XCTAssertEqual(reloaded.initialControlMode, .global)
    }

    @MainActor
    func testMenuBarVolumeReflectsActiveMode() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.configureTestState(devices: [speaker], applications: [], defaultOutput: speaker.id,
                                 mode: .channels, initialVolume: 0.6)

        let initial = model.menuBarVolume
        XCTAssertEqual(initial.level ?? -1, 0.6, accuracy: 0.001)
        XCTAssertFalse(initial.muted)

        model.setChannelVolume(.media, 0.25)
        let lowered = model.menuBarVolume
        XCTAssertEqual(lowered.level ?? -1, 0.25, accuracy: 0.001)
        XCTAssertFalse(lowered.muted)

        model.setChannelMuted(.media)
        let muted = model.menuBarVolume
        XCTAssertEqual(muted.level ?? -1, 0, accuracy: 0.001)
        XCTAssertTrue(muted.muted)
    }

    @MainActor
    func testPinnedStateResetsAndMasterMuteGuardsUnavailableDevice() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults, applySystemEffects: false)
        XCTAssertFalse(prefs.isPinned)
        prefs.isPinned = true
        prefs.resetToDefaults()
        XCTAssertFalse(prefs.isPinned)

        // Pin state is transient and must not persist across reloads.
        prefs.isPinned = true
        let reloaded = AppPreferences(defaults: defaults, applySystemEffects: false)
        XCTAssertFalse(reloaded.isPinned)

        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.toggleMasterMute()
        XCTAssertEqual(model.masterVolume, 1, accuracy: 0.001)
        XCTAssertNil(model.error)
    }

    @MainActor
    func testInteractiveModeSwitchIsImmediateAndPreservesAppList() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let media = AudioApplication(id: "com.google.Chrome", name: "Chrome", icon: nil,
                                     processes: [2], playing: true)
        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.configureTestState(devices: [speaker], applications: [media], defaultOutput: speaker.id,
                                 mode: .global, initialVolume: 0.5)

        model.setMode(.channels)
        XCTAssertEqual(model.mode, .channels)
        XCTAssertEqual(model.displayedMode, .channels)
        XCTAssertFalse(model.switchingMode)
        XCTAssertFalse(model.showSwitchingIndicator)
        XCTAssertEqual(model.applications.map(\.id), [media.id])

        model.setMode(.perApp)
        XCTAssertEqual(model.mode, .perApp)
        XCTAssertEqual(model.displayedMode, .perApp)
        XCTAssertFalse(model.switchingMode)
        XCTAssertFalse(model.showSwitchingIndicator)
        XCTAssertEqual(model.applications.map(\.id), [media.id])
    }

    @MainActor
    func testMixerPanelMeasuresValidHeightsAcrossAllModes() {
        let suiteName = "SoundChannelsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let speaker = OutputDevice(id: 100, uid: "speaker", name: "内置扬声器", isBuiltIn: true, isBluetooth: false)
        let apps = [
            AudioApplication(id: "com.tencent.xinWeChat", name: "微信", icon: nil, processes: [1], playing: true, usingInput: true, nativeOutputUIDs: [speaker.uid]),
            AudioApplication(id: "com.google.Chrome", name: "Chrome", icon: nil, processes: [2], playing: true),
            AudioApplication(id: "com.netease.163music", name: "网易云音乐", icon: nil, processes: [3], playing: false),
            AudioApplication(id: "com.apple.Music", name: "音乐", icon: nil, processes: [4], playing: false),
            AudioApplication(id: "com.google.antigravity", name: "Antigravity", icon: nil, processes: [5], playing: false)
        ]

        _ = NSApplication.shared
        let prefs = AppPreferences(defaults: defaults, applySystemEffects: false)
        prefs.setLanguage(.zhHans)
        let model = AudioModel(defaults: defaults, startMonitoring: false)
        model.configureTestState(devices: [speaker], applications: apps, defaultOutput: speaker.id,
                                 mode: .global, initialVolume: 0.5)

        let hosting = NSHostingView(rootView: MixerPanelView(model: model, preferences: prefs))

        func measureHeight() -> CGFloat {
            hosting.layoutSubtreeIfNeeded()
            return hosting.fittingSize.height
        }

        let globalHeight = measureHeight()
        XCTAssertTrue(globalHeight > 140 && globalHeight < 320, "Unexpected global height: \(globalHeight)")

        model.setMode(.channels)
        let standardHeight = measureHeight()
        XCTAssertTrue(standardHeight > globalHeight + 140 && standardHeight < 650, "Unexpected standard height: \(standardHeight)")

        model.setMode(.perApp)
        let advancedHeight = measureHeight()
        XCTAssertTrue(advancedHeight > 420 && advancedHeight < 700, "Unexpected advanced (5 apps) height: \(advancedHeight)")

        prefs.showingSettings = true
        let settingsHeight = measureHeight()
        XCTAssertTrue(settingsHeight > 400 && settingsHeight < 750, "Unexpected settings height: \(settingsHeight)")
    }

    @MainActor
    func testIndependentModeInheritsVolumeAndRestoresNativePlayback() async throws {
        guard ProcessInfo.processInfo.environment["SOUNDCHANNELS_AUDIO_MODE_INTEGRATION"] == "1" else {
            throw XCTSkip("Requires the default built-in output and system audio capture permission")
        }
        let device = try XCTUnwrap(Hardware.devices.first { $0.id == Hardware.defaultOutput })
        let original = try XCTUnwrap(Hardware.outputVolume(device.id))
        guard device.isBuiltIn, original > 0.1, original < 0.9, !Hardware.outputMuted(device.id) else {
            throw XCTSkip("Requires an unmuted built-in speaker at a moderate volume")
        }
        let idle = !Hardware.applications.contains(where: \.playing)
        defer {
            if idle, Hardware.outputVolume(device.id) != original { try? Hardware.setOutputVolume(device.id, original) }
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let capacity: AVAudioFrameCount = 48000 * 25
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
        let samples = try XCTUnwrap(buffer.floatChannelData)
        buffer.frameLength = capacity
        for frame in 0..<Int(capacity) {
            let sample = Float(sin(Double(frame) * 2 * .pi * 997 / 48000) * 0.001)
            samples[0][frame] = sample
            samples[1][frame] = sample
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [url.path]
        try player.run()
        defer { if player.isRunning { player.terminate(); player.waitUntilExit() } }

        let model = AudioModel()
        model.setIndependent(true)
        let isSource = { (candidate: AudioApplication) in
            candidate.processes.contains {
                (try? Hardware.value($0, kAudioProcessPropertyPID, initial: pid_t(0))) == player.processIdentifier
            }
        }
        try await waitForModeCondition { model.independent && model.applications.contains(where: isSource) }
        let app = try XCTUnwrap(model.applications.first(where: isSource))
        XCTAssertEqual(model.setting(app.id).volume, Double(original), accuracy: 0.001)
        XCTAssertTrue(model.isNative(app))
        XCTAssertEqual(Hardware.outputVolume(device.id), original)
        let meter = try NativeOutputMeter(processes: app.processes, device: device)
        let nativePeak = meter.measurePeak()
        XCTAssertGreaterThan(nativePeak, 0.0001)

        let relayProcesses = Hardware.list(Hardware.system, kAudioHardwarePropertyProcessObjectList).filter {
            (try? Hardware.value($0, kAudioProcessPropertyPID, initial: pid_t(0))) == getpid()
        }
        let relayMeter = try NativeOutputMeter(processes: relayProcesses, device: device)
        let lowered = original * 0.75
        model.setVolume(app, Double(lowered))
        try await Task.sleep(for: .milliseconds(400))
        try await waitForModeCondition { !model.starting.contains(app.id) }
        XCTAssertNil(model.error)
        let gain = Hardware.outputGain(device.id, at: lowered) / Hardware.outputGain(device.id, at: original)
        XCTAssertEqual(relayMeter.measurePeak() / nativePeak, gain, accuracy: 0.02)
        XCTAssertEqual(Hardware.outputVolume(device.id), original)
        XCTAssertEqual(model.setting("other.app").volume, Double(original), accuracy: 0.001)

        if idle {
            let raised = original + 0.05
            model.setVolume(app, Double(raised))
            try await waitForModeCondition {
                (Hardware.outputVolume(device.id) ?? 0) > original || model.error != nil
            }
            XCTAssertNil(model.error)
        }

        model.setIndependent(false)
        try await waitForModeCondition { !model.switchingMode }
        XCTAssertFalse(model.independent)
        XCTAssertEqual(Hardware.outputVolume(device.id) ?? 0, original, accuracy: 0.001)
        XCTAssertEqual(meter.measurePeak(), nativePeak, accuracy: nativePeak * 0.02)
    }

    @MainActor
    private func waitForModeCondition(_ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The local audio device or test source did not become ready")
        throw POSIXError(.ETIMEDOUT)
    }

    // Opt in on a Mac with system-audio capture permission. Emits a very quiet
    // synthetic signal; does not record any other application's audio.
    func testRestoreReleasesSourceAndCaptureResources() throws {
        guard ProcessInfo.processInfo.environment["SOUNDCHANNELS_AUDIO_INTEGRATION"] == "1" else {
            throw XCTSkip("Requires local audio hardware and capture permission")
        }
        let device = try XCTUnwrap(Hardware.devices.first { $0.id == Hardware.defaultOutput })
        let initialVolume = Hardware.outputVolume(device.id)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000 * 30))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            for frame in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![channel][frame] = Float(sin(Double(frame) * 2 * .pi * 997 / 48000) * 0.001)
            }
        }
        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
        try file.write(from: buffer)
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [fileURL.path]
        try player.run()
        defer { if player.isRunning { player.terminate(); player.waitUntilExit() } }
        Thread.sleep(forTimeInterval: 0.5)
        let processes = Hardware.list(Hardware.system, kAudioHardwarePropertyProcessObjectList).filter {
            (try? Hardware.value($0, kAudioProcessPropertyPID, initial: pid_t(0))) == player.processIdentifier
        }
        XCTAssertFalse(processes.isEmpty)
        let app = AudioApplication(id: "test.restore", name: "Restoration test", icon: nil, processes: processes, playing: true)
        let meter = try NativeOutputMeter(processes: processes, device: device)
        let nativePeak = meter.measurePeak()
        XCTAssertGreaterThan(nativePeak, 0.00000001, "Synthetic source must reach native output before control")
        print("Native output attenuation relative to synthetic source: \(20 * log10(nativePeak / 0.001)) dB")
        let relayProcesses = Hardware.list(Hardware.system, kAudioHardwarePropertyProcessObjectList).filter {
            (try? Hardware.value($0, kAudioProcessPropertyPID, initial: pid_t(0))) == getpid()
        }
        XCTAssertFalse(relayProcesses.isEmpty)
        let relayMeter = try NativeOutputMeter(processes: relayProcesses, device: device)
        let tapsWithRelayMeter = Set(Hardware.list(Hardware.system, kAudioHardwarePropertyTapList))
        let controller = AudioController()
        let testSpecificDevice = ProcessInfo.processInfo.environment["SOUNDCHANNELS_DEVICE_TAP_TEST"] == "1"
        for gain: Float in [0.5, 0, 1] {
            let started = expectation(description: "Start app control")
            controller.configure(app: app, device: device, gain: gain,
                                 tapOutputUID: testSpecificDevice ? device.uid : nil) { result in
                if case .failure(let error) = result { XCTFail("\(error)") }
                started.fulfill()
            }
            wait(for: [started], timeout: 5)
            Thread.sleep(forTimeInterval: 0.4)
            let sampled = expectation(description: "Read capture amplitude")
            controller.sample { states in
                print("Captured source peak: \(states[app.id]?.peak ?? 0)")
                sampled.fulfill()
            }
            wait(for: [sampled], timeout: 5)
            let relayPeak = relayMeter.measurePeak()
            print("Output gain measurement: native=\(nativePeak), relay=\(relayPeak), gain=\(gain)")
            if gain == 0 {
                XCTAssertLessThan(relayPeak, nativePeak * 0.001, "Mute must silence physical relay output")
            } else {
                XCTAssertEqual(relayPeak / nativePeak, gain, accuracy: 0.02,
                               "Physical relay output must preserve the requested gain, including unity")
            }
            let stopped = expectation(description: "Restore system playback")
            controller.stopAll { result in
                if case .failure(let error) = result { XCTFail("\(error)") }
                stopped.fulfill()
            }
            wait(for: [stopped], timeout: 5)
            Thread.sleep(forTimeInterval: 0.3)
            XCTAssertEqual(meter.measurePeak() / nativePeak, 1, accuracy: 0.02,
                           "Restore must preserve native output amplitude, including from mute")
            XCTAssertEqual(Set(Hardware.list(Hardware.system, kAudioHardwarePropertyTapList)), tapsWithRelayMeter)
            XCTAssertEqual(Hardware.defaultOutput, device.id)
            XCTAssertEqual(Hardware.outputVolume(device.id), initialVolume)
            XCTAssertTrue(player.isRunning)
            XCTAssertTrue(processes.contains {
                (try? Hardware.value($0, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) == 1
            })
        }
    }
}

// Measures only the synthetic player's signal at its physical output stream.
// Audio stays in memory; no microphone or audio recording file is used.
private final class NativeOutputMeter {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var bridge: OpaquePointer?
    init(processes: [AudioObjectID], device output: OutputDevice) throws {
        let description = CATapDescription(processes: processes, deviceUID: output.uid, stream: 0)
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "Create test meter")
        let format = try Hardware.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Restoration test meter",
            kAudioAggregateDeviceUIDKey: "SoundChannels.test.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "Create meter device")
        bridge = try XCTUnwrap(SCBridgeCreate(format.mSampleRate, format.mSampleRate))
        try check(AudioDeviceCreateIOProcID(device, { d, n, i, it, o, ot, c in
            SCBridgeCapture(d, n, i, it, o, ot, c)
        }, UnsafeMutableRawPointer(bridge!), &io), "Create meter callback")
        try check(AudioDeviceStart(device, io), "Start meter")
    }
    func channelPeaks() -> (Float, Float) {
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
        defer { samples.deallocate() }
        var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 32768, mData: samples))
        var left: Float = 0, right: Float = 0
        for iteration in 0..<16 {
            SCBridgeRender(bridge!, &buffers, 4096)
            if iteration >= 8 {
                for frame in 0..<4096 {
                    left = max(left, abs(samples[2 * frame]))
                    right = max(right, abs(samples[2 * frame + 1]))
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return (left, right)
    }
    func measurePeak() -> Float {
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
        defer { samples.deallocate() }
        var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 32768, mData: samples))
        var peak: Float = 0
        // Drain old data first; collect only fresh callbacks in the second half.
        for iteration in 0..<16 {
            SCBridgeRender(bridge!, &buffers, 4096)
            Thread.sleep(forTimeInterval: 0.05)
            if iteration >= 8 { peak = max(peak, SCBridgePeak(bridge!)) }
        }
        return peak
    }
    deinit {
        if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io) }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        if let bridge { SCBridgeDestroy(bridge) }
    }
}
