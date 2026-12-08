import Foundation
import CoreAudio
import Darwin
import os

struct RouteSnapshot {
    let tapOutputUID: String?
    let processes: [AudioObjectID]
    let deviceUID: String
    let running: Bool
    let peak: Float
}

// All route lifetimes and AVAudioEngine operations stay on one queue.
// The UI receives value snapshots and never waits for hardware setup or teardown.
final class AudioController {
    private struct ManagedVolume {
        let original: Float
        var actual: Float
        var requested: Float
    }

    private let queue = DispatchQueue(label: "com.starchfilm.SoundChannels.audio", qos: .userInitiated)
    private var routes: [String: AudioRoute] = [:]
    private var nativeDuckingOutput: AudioObjectID?
    private var managedVolumes: [String: ManagedVolume] = [:]
    private var externallyAdjustedOutputs: Set<String> = []
    private let logger = Logger(subsystem: "com.starchfilm.SoundChannels", category: "Audio")
    func configure(app: AudioApplication, device: OutputDevice, gain: Float,
                   followsDeviceScale: Bool = false,
                   tapOutputUID: String? = nil,
                   completion: @escaping (Result<RouteSnapshot, Error>) -> Void) {
        queue.async {
            let began = ProcessInfo.processInfo.systemUptime
            let result = Result { () -> RouteSnapshot in
                let playbackGain = followsDeviceScale
                    ? self.playbackGain(gain, on: device, hardwareVolume: Hardware.outputVolume(device.id))
                    : gain
                let route: AudioRoute
                if let existing = self.routes[app.id], existing.processIDs == app.processes.sorted(),
                   existing.tapOutputUID == tapOutputUID, existing.isRunning {
                    try existing.switchOutput(to: device)
                    existing.setGain(playbackGain)
                    route = existing
                    let milliseconds = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
                    self.logger.notice("Reused capture channel; output switch completed in \(milliseconds) ms")
                } else {
                    try self.routes[app.id]?.stop()
                    self.routes.removeValue(forKey: app.id)
                    route = try AudioRoute(app: app, device: device, gain: playbackGain, tapOutputUID: tapOutputUID)
                    self.routes[app.id] = route
                }
                return self.snapshot(route)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
    func updateMix(levels: [String: Float], outputs: [OutputDevice], baselines: [String: Float],
                   raiseableOutputs: Set<String>, nativeCallIDs: Set<String> = [],
                   trialOutput: OutputDevice? = nil,
                   followsDeviceScale: Bool = true,
                   completion: @escaping (Result<Set<String>, Error>) -> Void) {
        queue.async {
            let result = Result {
                let target = trialOutput.flatMap { output in
                    self.routes.values.contains { $0.deviceUID == output.uid && $0.isRunning } ? output.id : nil
                }
                try self.updateNativeDuckingTrial(to: target)
                var limited: Set<String> = []
                let defaultOutput = Hardware.defaultOutput
                for output in outputs {
                    let routed = self.routes.filter { $0.value.deviceUID == output.uid }
                    let requested = routed.keys.compactMap { levels[$0] }.max() ?? 0
                    let muted = Hardware.outputMuted(output.id)
                    let actual = try self.updateVolume(on: output, requested: requested, baseline: baselines[output.uid],
                                                       canRaise: !muted && raiseableOutputs.contains(output.uid)) { volume in
                        for (id, route) in routed {
                            let level = levels[id] ?? 0
                            route.setGain(followsDeviceScale ? self.playbackGain(level, on: output, hardwareVolume: volume) : level)
                        }
                    }
                    var monitoredIDs = Set(routed.keys)
                    if output.id == defaultOutput { monitoredIDs.formUnion(nativeCallIDs) }
                    if muted {
                        limited.formUnion(monitoredIDs.filter { (levels[$0] ?? 0) > 0 })
                    } else if followsDeviceScale, let actual {
                        limited.formUnion(monitoredIDs.filter { (levels[$0] ?? 0) > actual + 0.01 })
                    }
                }
                return limited
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // The isolated trial uses a client-scoped request. Release our own request
    // before moving devices or restoring native playback.
    private func updateNativeDuckingTrial(to device: AudioObjectID?) throws {
        guard device != nativeDuckingOutput else { return }
        typealias Duck = @convention(c) (AudioObjectID, Float32, UnsafePointer<AudioTimeStamp>?, Float32) -> OSStatus
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AudioDeviceDuck") else {
            nativeDuckingOutput = nil
            throw AudioFailure(operation: "此系统不支持通话防压低实验", status: kAudioHardwareUnsupportedOperationError)
        }
        let request = unsafeBitCast(symbol, to: Duck.self)
        if let previous = nativeDuckingOutput {
            nativeDuckingOutput = nil
            let status = request(previous, 1, nil, 0.1)
            if status != kAudioHardwareBadDeviceError, status != kAudioHardwareBadObjectError {
                try check(status, "释放通话防压低请求")
            }
        }
        if let device {
            try check(request(device, 0.999, nil, 0.1), "启用通话防压低请求")
            nativeDuckingOutput = device
        }
    }

    private func playbackGain(_ level: Float, on output: OutputDevice, hardwareVolume: Float?) -> Float {
        guard level > 0 else { return 0 }
        guard let hardwareVolume else { return level }
        guard hardwareVolume > level else { return 1 }
        return Hardware.outputGain(output.id, at: level) / Hardware.outputGain(output.id, at: hardwareVolume)
    }

    private func updateVolume(on output: OutputDevice, requested: Float, baseline: Float? = nil, canRaise: Bool,
                              applyGains: (Float?) -> Void) throws -> Float? {
        guard let current = Hardware.outputVolume(output.id) else {
            applyGains(nil)
            return nil
        }
        if let managed = managedVolumes[output.uid], abs(current - managed.actual) > 0.001 {
            managedVolumes.removeValue(forKey: output.uid)
            externallyAdjustedOutputs.insert(output.uid)
        }
        if managedVolumes[output.uid] == nil, let baseline, abs(current - baseline) > 0.001 {
            externallyAdjustedOutputs.insert(output.uid)
        }
        let original = managedVolumes[output.uid]?.original ?? current
        let next = canRaise && !externallyAdjustedOutputs.contains(output.uid) ? max(original, requested) : original
        guard abs(next - (managedVolumes[output.uid]?.requested ?? current)) > 0.001 else {
            applyGains(current)
            return current
        }
        if next > current {
            applyGains(next)
            // Let the output callbacks lower digital gains before raising the device.
            let frames = (try? Hardware.value(output.id, kAudioDevicePropertyBufferFrameSize, initial: UInt32(512))) ?? 512
            let rate = (try? Hardware.value(output.id, kAudioDevicePropertyNominalSampleRate, initial: Float64(48000))) ?? 48000
            Thread.sleep(forTimeInterval: min(0.1, 2 * Double(frames) / max(8000, rate) + 0.015))
            if let updated = Hardware.outputVolume(output.id), abs(updated - current) > 0.001 {
                managedVolumes.removeValue(forKey: output.uid)
                externallyAdjustedOutputs.insert(output.uid)
                applyGains(updated)
                return updated
            }
        }
        do {
            try Hardware.setOutputVolume(output.id, next)
        } catch {
            applyGains(Hardware.outputVolume(output.id))
            throw error
        }
        let actual = Hardware.outputVolume(output.id) ?? next
        managedVolumes[output.uid] = next > original
            ? ManagedVolume(original: original, actual: actual, requested: next)
            : nil
        applyGains(actual)
        return actual
    }
    func stop(_ id: String, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            let result = Result {
                let route = self.routes.removeValue(forKey: id)
                try route?.stop()
                if let duckingDevice = self.nativeDuckingOutput {
                    let devices = Hardware.devices
                    let activeOnDucking = self.routes.values.contains { route in
                        route.isRunning && devices.first(where: { $0.uid == route.deviceUID })?.id == duckingDevice
                    }
                    if !activeOnDucking {
                        try? self.updateNativeDuckingTrial(to: nil)
                    }
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
    func stopAll(forceReleaseRoutes: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            var failure: Error?
            do { try self.updateNativeDuckingTrial(to: nil) }
            catch { failure = error }
            let devicesByUID = Dictionary(uniqueKeysWithValues: Hardware.devices.map { ($0.uid, $0) })
            var failedVolumeUIDs: Set<String> = []
            for uid in Array(self.managedVolumes.keys) {
                guard let output = devicesByUID[uid] else {
                    self.managedVolumes.removeValue(forKey: uid)
                    continue
                }
                do {
                    _ = try self.updateVolume(on: output, requested: 0, canRaise: false) { _ in }
                } catch {
                    failedVolumeUIDs.insert(uid)
                    if failure == nil { failure = error }
                }
            }
            for id in Array(self.routes.keys) {
                guard let route = self.routes[id] else { continue }
                if !forceReleaseRoutes && failedVolumeUIDs.contains(route.deviceUID) {
                    continue
                }
                self.routes.removeValue(forKey: id)
                do {
                    try route.stop()
                } catch {
                    if failure == nil { failure = error }
                }
            }
            if self.routes.isEmpty && self.managedVolumes.isEmpty {
                self.externallyAdjustedOutputs.removeAll()
            }
            let result: Result<Void, Error> = failure.map { .failure($0) } ?? .success(())
            DispatchQueue.main.async { completion(result) }
        }
    }
    func sample(completion: @escaping ([String: RouteSnapshot]) -> Void) {
        queue.async {
            let values = self.routes.mapValues { self.snapshot($0) }
            DispatchQueue.main.async { completion(values) }
        }
    }
    private func snapshot(_ route: AudioRoute) -> RouteSnapshot {
        RouteSnapshot(tapOutputUID: route.tapOutputUID, processes: route.processIDs, deviceUID: route.deviceUID, running: route.isRunning, peak: route.peak)
    }
}
