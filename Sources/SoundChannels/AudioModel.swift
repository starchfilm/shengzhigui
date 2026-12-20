import AppKit
import Combine
import CoreAudio

enum ControlMode: String, CaseIterable, Identifiable {
    case global
    case channels
    case perApp

    var id: Self { self }

    var title: String {
        switch self {
        case .global: "全局"
        case .channels: "标准"
        case .perApp: "高级"
        }
    }
}

enum AudioChannel: String, CaseIterable, Identifiable {
    case call
    case media

    var id: Self { self }

    var title: String {
        switch self {
        case .call: "通话"
        case .media: "媒体"
        }
    }

    var systemImage: String {
        switch self {
        case .call: "phone.fill"
        case .media: "music.note"
        }
    }

    var emptyDescription: String {
        switch self {
        case .call: "当前无活跃通话"
        case .media: "暂无媒体应用"
        }
    }

    var opposite: AudioChannel {
        switch self {
        case .call: .media
        case .media: .call
        }
    }
}

struct AppSetting {
    static let volumeTolerance = 0.005

    var volume: Double
    var muted = false
    var outputUID = ""

    var effectiveVolume: Float { muted ? 0 : Float(volume) }

    func keepsNativePlayback(initialVolume: Double, duringCall: Bool) -> Bool {
        guard !muted, outputUID.isEmpty else { return false }
        return abs(volume - initialVolume) < Self.volumeTolerance ||
            (duringCall && volume > initialVolume)
    }
}

@MainActor final class AudioModel: ObservableObject {
    static let callProtectionDefaultsKey = "SoundChannelsCallProtectionExperiment"

    @Published private(set) var devices: [OutputDevice] = []
    @Published private(set) var applications: [AudioApplication] = []
    @Published private(set) var defaultOutput: AudioObjectID = 0
    @Published private(set) var mode: ControlMode = .global
    @Published private(set) var pendingMode: ControlMode?
    @Published private(set) var showSwitchingIndicator = false
    var displayedMode: ControlMode { pendingMode ?? mode }
    var independent: Bool { mode != .global }
    @Published private(set) var callProtection: Bool
    @Published private(set) var defaultOutputIsBluetooth = false
    @Published private(set) var switchingMode = false
    @Published private(set) var changingOutput = false
    @Published private(set) var starting: Set<String> = []
    @Published private(set) var limited: Set<String> = []
    @Published private(set) var failures: Set<String> = []
    @Published private(set) var usesMicrophone = false
    @Published private(set) var masterVolume: Double = 1
    @Published private(set) var masterVolumeAvailable = false
    @Published private(set) var currentDeviceVolume: Double?
    @Published var error: String?
    var adjustingMasterVolume = false

    @Published private var settings: [String: AppSetting] = [:]
    @Published private var channelSettings: [AudioChannel: AppSetting] = [:]
    @Published private(set) var channelOverrides: [String: AudioChannel] = [:]
    private let defaults: UserDefaults
    private var terminating = false
    private var initialVolume: Double = 1
    private var initialOutputID: AudioObjectID = 0
    private var preMuteMasterVolume: Double = 0.5
    private var outputBaselines: [String: Float] = [:]
    private var failedProcesses: [String: [AudioObjectID]] = [:]
    private var routeStates: [String: RouteSnapshot] = [:]
    private let controller = AudioController()
    private let hardwareQueue = DispatchQueue(label: "com.starchfilm.SoundChannels.hardware", qos: .userInitiated)
    private var refreshing = false
    private var pendingMix: DispatchWorkItem?
    private var switchingIndicatorWork: DispatchWorkItem?
    private var timer: Timer?

    init(defaults: UserDefaults = .standard, startMonitoring: Bool = true) {
        self.defaults = defaults
        self.callProtection = defaults.bool(forKey: Self.callProtectionDefaultsKey)
        if startMonitoring {
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
    }

    func configureTestState(devices: [OutputDevice], applications: [AudioApplication],
                            defaultOutput: AudioObjectID, independent: Bool = true) {
        configureTestState(devices: devices, applications: applications,
                           defaultOutput: defaultOutput, mode: independent ? .perApp : .global)
    }

    func configureTestState(devices: [OutputDevice], applications: [AudioApplication],
                            defaultOutput: AudioObjectID, mode: ControlMode,
                            initialVolume: Double = 1) {
        self.devices = devices
        self.applications = applications
        self.defaultOutput = defaultOutput
        self.mode = mode
        self.initialVolume = initialVolume
        self.initialOutputID = defaultOutput
        self.usesMicrophone = applications.contains(where: \.isCallActive)
        self.defaultOutputIsBluetooth = devices.first(where: { $0.id == defaultOutput })?.isBluetooth ?? false
    }

    func setting(_ id: String) -> AppSetting { settings[id] ?? AppSetting(volume: initialVolume) }

    func channelSetting(_ channel: AudioChannel) -> AppSetting {
        channelSettings[channel] ?? AppSetting(volume: initialVolume)
    }

    func channel(for app: AudioApplication) -> AudioChannel {
        channelOverrides[app.id] ?? (app.isCallActive ? .call : .media)
    }

    func applications(in channel: AudioChannel) -> [AudioApplication] {
        applications.filter { self.channel(for: $0) == channel }
    }

    func effectiveSetting(for app: AudioApplication) -> AppSetting {
        mode == .channels ? channelSetting(channel(for: app)) : setting(app.id)
    }

    func refresh() {
        guard !refreshing, !terminating else { return }
        refreshing = true
        hardwareQueue.async {
            let devices = Hardware.devices
            let output = Hardware.defaultOutput
            let applications = Hardware.applications
            let volumes = Dictionary(uniqueKeysWithValues: devices.compactMap { device in
                Hardware.outputVolume(device.id).map { (device.uid, $0) }
            })
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshing = false
                guard !self.terminating else { return }
                if self.devices != devices { self.devices = devices }
                self.defaultOutput = output
                self.defaultOutputIsBluetooth = devices.first(where: { $0.id == output })?.isBluetooth ?? false
                let currentVolume = devices.first { $0.id == output }.flatMap { volumes[$0.uid] }.map(Double.init)
                if self.currentDeviceVolume != currentVolume { self.currentDeviceVolume = currentVolume }
                if !self.independent, !self.adjustingMasterVolume {
                    let volume = devices.first { $0.id == output }.flatMap { volumes[$0.uid] }
                    self.masterVolumeAvailable = volume != nil
                    if let volume { self.masterVolume = Double(volume) }
                }
                guard !self.switchingMode else { return }
                if !self.independent {
                    self.initialVolume = self.masterVolumeAvailable ? self.masterVolume : 1
                    self.initialOutputID = output
                    self.outputBaselines = volumes
                }
                self.outputBaselines.merge(volumes) { original, _ in original }
                if self.initialOutputID != output {
                    let uid = devices.first { $0.id == output }?.uid
                    let nextVolume = uid.flatMap { self.outputBaselines[$0] } ?? 1
                    let inherited = self.applications.filter {
                        self.setting($0.id).keepsNativePlayback(initialVolume: self.initialVolume, duringCall: false)
                    }
                    for app in inherited { self.settings.removeValue(forKey: app.id) }
                    for channel in AudioChannel.allCases where
                        self.channelSetting(channel).keepsNativePlayback(initialVolume: self.initialVolume, duringCall: false) {
                        self.channelSettings.removeValue(forKey: channel)
                    }
                    self.initialOutputID = output
                    self.initialVolume = Double(nextVolume)
                }
                let previousApps = Dictionary(uniqueKeysWithValues: self.applications.map { ($0.id, $0) })
                let validUIDs = Set(devices.map(\.uid))
                let stabilizedApps = applications.map { app -> AudioApplication in
                    var next = app
                    if next.nativeOutputUIDs.isEmpty,
                       let previous = previousApps[app.id],
                       !previous.nativeOutputUIDs.isEmpty,
                       next.usingInput || self.routeStates[app.id] != nil {
                        next.nativeOutputUIDs = previous.nativeOutputUIDs.intersection(validUIDs)
                    }
                    return next
                }
                let order = self.applications.map(\.id)
                self.applications = stabilizedApps.sorted {
                    let left = order.firstIndex(of: $0.id) ?? Int.max
                    let right = order.firstIndex(of: $1.id) ?? Int.max
                    if left != right { return left < right }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                self.usesMicrophone = self.applications.contains(where: \.isCallActive)
                for app in self.applications where self.failedProcesses[app.id] != app.processes.sorted() {
                    self.failures.remove(app.id)
                }
                self.controller.sample { [weak self] states in
                    guard let self, !self.switchingMode, !self.terminating else { return }
                    self.routeStates = states
                    self.reconcileRoutes()
                }
            }
        }
    }

    func setIndependent(_ enabled: Bool) {
        setMode(enabled ? .perApp : .global)
    }

    func setMode(_ target: ControlMode) {
        guard target != mode, !switchingMode, !changingOutput, !terminating else { return }
        error = nil
        switch (mode, target) {
        case (.global, .channels), (.global, .perApp):
            if defaultOutput != 0 {
                initialOutputID = defaultOutput
                let baseline = currentDeviceVolume ?? (masterVolumeAvailable ? masterVolume : 1)
                initialVolume = baseline
                if let uid = devices.first(where: { $0.id == defaultOutput })?.uid,
                   outputBaselines[uid] == nil {
                    outputBaselines[uid] = Float(baseline)
                }
                pendingMode = nil
                mode = target
                refresh()
            } else {
                switchingMode = true
                pendingMode = target
                scheduleSwitchingIndicator()
                hardwareQueue.async {
                    let device = Hardware.defaultOutput
                    let volume = Hardware.outputVolume(device)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.terminating else { return }
                        self.cancelSwitchingIndicator()
                        self.initialVolume = Double(volume ?? 1)
                        self.initialOutputID = device
                        if let uid = self.devices.first(where: { $0.id == device })?.uid, let volume {
                            self.outputBaselines[uid] = volume
                        }
                        self.pendingMode = nil
                        self.mode = target
                        self.switchingMode = false
                        self.refresh()
                    }
                }
            }
        case (_, .global):
            if routeStates.isEmpty, let currentDeviceVolume {
                masterVolume = currentDeviceVolume
                masterVolumeAvailable = true
            }
            pendingMode = .global
            switchingMode = true
            scheduleSwitchingIndicator()
            restoreGlobal()
        case (.channels, .perApp):
            var nextSettings: [String: AppSetting] = [:]
            for app in applications {
                let active = channelSetting(channel(for: app))
                if !active.keepsNativePlayback(initialVolume: initialVolume, duringCall: false) {
                    nextSettings[app.id] = active
                }
            }
            settings = nextSettings
            pendingMix?.cancel()
            pendingMix = nil
            pendingMode = nil
            mode = .perApp
            reconcileRoutes()
        case (.perApp, .channels):
            pendingMix?.cancel()
            pendingMix = nil
            pendingMode = nil
            mode = .channels
            reconcileRoutes()
        default:
            break
        }
    }

    private func scheduleSwitchingIndicator() {
        switchingIndicatorWork?.cancel()
        showSwitchingIndicator = false
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.switchingMode else { return }
            self.showSwitchingIndicator = true
        }
        switchingIndicatorWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func cancelSwitchingIndicator() {
        switchingIndicatorWork?.cancel()
        switchingIndicatorWork = nil
        showSwitchingIndicator = false
    }

    func setCallProtection(_ enabled: Bool) {
        guard enabled != callProtection else { return }
        callProtection = enabled
        defaults.set(enabled, forKey: Self.callProtectionDefaultsKey)
        error = nil
        if independent, !switchingMode, !changingOutput, !terminating {
            reconcileRoutes()
        }
    }

    func setDefaultOutput(_ id: AudioObjectID) {
        guard id != defaultOutput, !switchingMode, !changingOutput, !terminating else { return }
        changingOutput = true
        if independent {
            pendingMix?.cancel()
            pendingMix = nil
            controller.updateMix(levels: currentLevels, outputs: devices, baselines: outputBaselines,
                                 raiseableOutputs: [], followsDeviceScale: true) { [weak self] result in
                guard let self, !self.terminating else { return }
                switch result {
                case .success: self.changeDefaultOutput(id)
                case .failure(let error):
                    self.changingOutput = false
                    self.error = error.localizedDescription
                }
            }
        } else {
            changeDefaultOutput(id)
        }
    }

    private func changeDefaultOutput(_ id: AudioObjectID) {
        hardwareQueue.async {
            let result = Result { try Hardware.set(Hardware.system, kAudioHardwarePropertyDefaultOutputDevice, id) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.terminating else { return }
                self.changingOutput = false
                switch result {
                case .success: self.defaultOutput = id
                case .failure(let error): self.error = error.localizedDescription
                }
                self.refresh()
            }
        }
    }

    var menuBarVolume: (level: Double?, muted: Bool) {
        switch mode {
        case .global:
            (masterVolumeAvailable ? masterVolume : nil, masterVolumeAvailable && masterVolume <= 0.001)
        case .channels:
            {
                let media = channelSetting(.media)
                return (media.muted ? 0 : media.volume, media.muted || media.volume <= 0.001)
            }()
        case .perApp:
            (currentDeviceVolume, (currentDeviceVolume ?? 1) <= 0.001)
        }
    }

    func setMasterVolume(_ volume: Double) {
        guard !independent, !switchingMode, !changingOutput, !terminating else { return }
        masterVolume = volume
        currentDeviceVolume = volume
        let device = defaultOutput
        hardwareQueue.async {
            do { try Hardware.setOutputVolume(device, Float(volume)) }
            catch { DispatchQueue.main.async { self.error = error.localizedDescription } }
        }
    }

    func toggleMasterMute() {
        guard !independent, masterVolumeAvailable, !switchingMode, !changingOutput, !terminating else { return }
        if masterVolume <= 0.001 {
            setMasterVolume(preMuteMasterVolume > 0.01 ? preMuteMasterVolume : 0.5)
        } else {
            preMuteMasterVolume = masterVolume
            setMasterVolume(0)
        }
    }

    func setVolume(_ app: AudioApplication, _ volume: Double) {
        updateSetting(app) { $0.volume = volume }
    }

    func setMuted(_ app: AudioApplication) {
        updateSetting(app) { $0.muted.toggle() }
    }

    func setOutput(_ app: AudioApplication, _ uid: String) {
        updateSetting(app) { $0.outputUID = uid }
    }

    private func updateSetting(_ app: AudioApplication, _ update: (inout AppSetting) -> Void) {
        guard mode == .perApp, !switchingMode, !changingOutput, !terminating else { return }
        var current = setting(app.id)
        update(&current)
        settings[app.id] = current
        failures.remove(app.id)
        scheduleReconcile()
    }

    func setChannelVolume(_ channel: AudioChannel, _ volume: Double) {
        updateChannelSetting(channel) { $0.volume = volume }
    }

    func setChannelMuted(_ channel: AudioChannel) {
        updateChannelSetting(channel) { $0.muted.toggle() }
    }

    func setChannelOutput(_ channel: AudioChannel, _ uid: String) {
        updateChannelSetting(channel) { $0.outputUID = uid }
    }

    private func updateChannelSetting(_ channel: AudioChannel, _ update: (inout AppSetting) -> Void) {
        guard mode == .channels, !switchingMode, !changingOutput, !terminating else { return }
        var current = channelSetting(channel)
        update(&current)
        channelSettings[channel] = current
        for app in applications where self.channel(for: app) == channel {
            failures.remove(app.id)
        }
        scheduleReconcile()
    }

    func setChannelOverride(_ app: AudioApplication, to target: AudioChannel?) {
        guard mode == .channels, !switchingMode, !changingOutput, !terminating else { return }
        let automatic: AudioChannel = app.isCallActive ? .call : .media
        if let target, target != automatic {
            channelOverrides[app.id] = target
        } else {
            channelOverrides.removeValue(forKey: app.id)
        }
        failures.remove(app.id)
        scheduleReconcile()
    }

    func clearChannelOverrides() {
        guard mode == .channels, !switchingMode, !changingOutput, !terminating, !channelOverrides.isEmpty else { return }
        for id in channelOverrides.keys { failures.remove(id) }
        channelOverrides.removeAll()
        scheduleReconcile()
    }

    private func scheduleReconcile() {
        guard pendingMix == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingMix = nil
            self?.reconcileRoutes()
        }
        pendingMix = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: work)
    }

    func isNative(_ app: AudioApplication) -> Bool {
        effectiveSetting(for: app).keepsNativePlayback(initialVolume: initialVolume, duringCall: app.isCallActive)
    }

    func isCallOnOutput(_ app: AudioApplication, _ output: OutputDevice) -> Bool {
        app.isCallActive && (app.nativeOutputUIDs.isEmpty ? output.id == defaultOutput : app.nativeOutputUIDs.contains(output.uid))
    }

    func protectedCallOutput() -> OutputDevice? {
        guard independent, callProtection else { return nil }
        return devices.first { output in
            output.id == defaultOutput && !output.isBluetooth &&
                applications.contains { isCallOnOutput($0, output) }
        }
    }

    func expectedTapOutputUID(for app: AudioApplication, on output: OutputDevice) -> String? {
        guard app.isCallActive else { return nil }
        if app.nativeOutputUIDs.count == 1 { return app.nativeOutputUIDs.first }
        if app.nativeOutputUIDs.contains(output.uid) { return output.uid }
        return nil
    }

    func isCallProtectedMedia(_ app: AudioApplication) -> Bool {
        guard !app.isCallActive, let trial = protectedCallOutput(),
              let selected = selectedDevice(app) else { return false }
        return selected.uid == trial.uid
    }

    private func selectedDevice(_ app: AudioApplication) -> OutputDevice? {
        let uid = effectiveSetting(for: app).outputUID
        return devices.first { uid.isEmpty ? $0.id == defaultOutput : $0.uid == uid }
    }

    private var currentLevels: [String: Float] {
        Dictionary(uniqueKeysWithValues: applications.map { ($0.id, effectiveSetting(for: $0).effectiveVolume) })
    }

    private func reconcileRoutes() {
        guard !switchingMode, !changingOutput, !terminating else { return }
        if mode == .channels {
            for channel in AudioChannel.allCases {
                let value = channelSetting(channel)
                if !value.outputUID.isEmpty, !devices.contains(where: { $0.uid == value.outputUID }) {
                    var restored = value
                    restored.outputUID = ""
                    channelSettings[channel] = restored
                    for app in applications where self.channel(for: app) == channel {
                        failures.remove(app.id)
                    }
                    error = "\(channel.title)通道的输出设备已断开，已改用默认设备。"
                }
            }
        }
        var groups: [String: [AudioApplication]] = [:]
        for app in applications {
            if mode == .perApp {
                let value = setting(app.id)
                if !value.outputUID.isEmpty, !devices.contains(where: { $0.uid == value.outputUID }) {
                    var restored = value
                    restored.outputUID = ""
                    settings[app.id] = restored
                    failures.remove(app.id)
                    error = "\(app.name)的输出设备已断开，已改用默认设备。"
                }
            }
            if independent, let output = selectedDevice(app), app.playing || routeStates[app.id] != nil {
                groups[output.uid, default: []].append(app)
            }
        }

        let trialOutput = protectedCallOutput()
        let levels = currentLevels
        let nativeCallIDs = Set(applications.filter { $0.isCallActive && isNative($0) }.map(\.id))
        var wanted: [String: (AudioApplication, OutputDevice)] = [:]
        var raiseableOutputs: Set<String> = []
        for output in devices {
            guard let apps = groups[output.uid] else { continue }
            let aboveBaseline = apps.contains {
                !isNative($0) && (levels[$0.id] ?? 0) > (outputBaselines[output.uid] ?? 1) + 0.001
            }
            // Keep a native voice client at its existing hardware volume.
            // Only the built-in output can be guaranteed to remain connected for restoration.
            let canRaise = independent && aboveBaseline &&
                output.isBuiltIn && output.id == defaultOutput && !usesMicrophone
            for app in apps where !isNative(app) || canRaise || (trialOutput?.uid == output.uid && !app.isCallActive) {
                if app.playing || routeMatches(app, output) {
                    wanted[app.id] = (app, output)
                }
            }
            if canRaise, applications.filter(\.playing).allSatisfy({ app in
                guard let target = selectedDevice(app) else { return false }
                return routeMatches(app, target) && !starting.contains(app.id) && !failures.contains(app.id)
            }), apps.allSatisfy({
                routeMatches($0, output)
            }) {
                raiseableOutputs.insert(output.uid)
            }
        }

        // Lower the device before releasing any route back to its native output.
        controller.updateMix(levels: levels, outputs: devices, baselines: outputBaselines,
                             raiseableOutputs: raiseableOutputs, nativeCallIDs: nativeCallIDs,
                             trialOutput: trialOutput, followsDeviceScale: true) { [weak self] result in
            guard let self, !self.switchingMode, !self.terminating else { return }
            switch result {
            case .success(let ids):
                if self.limited != ids { self.limited = ids }
            case .failure(let error): self.error = error.localizedDescription
            }
        }
        for id in Array(routeStates.keys) where wanted[id] == nil && !starting.contains(id) {
            stop(id)
        }
        for (id, entry) in wanted where !routeMatches(entry.0, entry.1) &&
            !starting.contains(id) && !failures.contains(id) {
            start(entry.0, device: entry.1)
        }
    }

    private func routeMatches(_ app: AudioApplication, _ output: OutputDevice) -> Bool {
        guard let state = routeStates[app.id] else { return false }
        return state.running &&
            state.processes == app.processes.sorted() &&
            state.deviceUID == output.uid &&
            state.tapOutputUID == expectedTapOutputUID(for: app, on: output)
    }

    private func start(_ app: AudioApplication, device: OutputDevice) {
        starting.insert(app.id)
        controller.configure(app: app, device: device, gain: effectiveSetting(for: app).effectiveVolume,
                             followsDeviceScale: true,
                             tapOutputUID: expectedTapOutputUID(for: app, on: device)) { [weak self] result in
            guard let self else { return }
            self.starting.remove(app.id)
            guard !self.terminating, !self.switchingMode else { return }
            switch result {
            case .success(let state): self.routeStates[app.id] = state
            case .failure(let error):
                self.failedProcesses[app.id] = app.processes.sorted()
                self.failures.insert(app.id)
                self.error = "\(app.name) · \(error.localizedDescription)"
            }
            self.reconcileRoutes()
        }
    }

    private func stop(_ id: String) {
        starting.insert(id)
        controller.stop(id) { [weak self] result in
            guard let self else { return }
            self.starting.remove(id)
            guard !self.terminating, !self.switchingMode else { return }
            switch result {
            case .success:
                self.routeStates.removeValue(forKey: id)
                self.reconcileRoutes()
            case .failure(let error):
                self.routeStates.removeValue(forKey: id)
                self.error = error.localizedDescription
                self.reconcileRoutes()
            }
        }
    }

    func quit() {
        NSApp.terminate(nil)
    }

    func prepareToTerminate(_ completion: @escaping (Bool) -> Void) {
        guard !terminating else { return }
        terminating = true
        switchingMode = true
        timer?.invalidate()
        timer = nil
        restoreGlobal(forceReleaseRoutes: true, completion: completion)
    }

    private func restoreGlobal(forceReleaseRoutes: Bool = false, completion: ((Bool) -> Void)? = nil) {
        pendingMix?.cancel()
        pendingMix = nil
        controller.stopAll(forceReleaseRoutes: forceReleaseRoutes) { [weak self] result in
            guard let self else {
                completion?(true)
                return
            }
            self.cancelSwitchingIndicator()
            self.pendingMode = nil
            self.switchingMode = false
            switch result {
            case .success:
                self.clearIndependentState()
                if let completion { completion(true) } else { self.refresh() }
            case .failure(let error):
                if forceReleaseRoutes {
                    self.clearIndependentState()
                    completion?(true)
                } else {
                    self.error = "恢复全局音量未完成，请重试。\(error.localizedDescription)"
                    completion?(false)
                }
            }
        }
    }

    private func clearIndependentState() {
        mode = .global
        routeStates.removeAll()
        settings.removeAll()
        channelSettings.removeAll()
        channelOverrides.removeAll()
        starting.removeAll()
        failures.removeAll()
        failedProcesses.removeAll()
        limited.removeAll()
        outputBaselines.removeAll()
        if terminating {
            applications.removeAll()
            usesMicrophone = false
        }
    }

    func openPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
    }
}
