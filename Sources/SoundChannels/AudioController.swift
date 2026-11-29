import Foundation
import CoreAudio
import os

struct RouteSnapshot {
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
    private var managedVolumes: [String: ManagedVolume] = [:]
    private var externallyAdjustedOutputs: Set<String> = []
    private let logger = Logger(subsystem: "com.starchfilm.SoundChannels", category: "Audio")
    func configure(app: AudioApplication, device: OutputDevice, gain: Float,
                   followsDeviceScale: Bool = false,
                   completion: @escaping (Result<RouteSnapshot, Error>) -> Void) {
        queue.async {
            let began = ProcessInfo.processInfo.systemUptime
            let result = Result { () -> RouteSnapshot in
                let playbackGain = followsDeviceScale
                    ? self.playbackGain(gain, on: device, hardwareVolume: Hardware.outputVolume(device.id))
                    : gain
                let route: AudioRoute
                if let existing = self.routes[app.id], existing.processIDs == app.processes.sorted(), existing.isRunning {
                    try existing.switchOutput(to: device)
                    existing.setGain(playbackGain)
                    route = existing
                    let milliseconds = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
                    self.logger.notice("Reused capture channel; output switch completed in \(milliseconds) ms")
                } else {
                    try self.routes[app.id]?.stop()
                    self.routes.removeValue(forKey: app.id)
                    route = try AudioRoute(app: app, device: device, gain: playbackGain)
                    self.routes[app.id] = route
                }
                return self.snapshot(route)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
    func updateMix(levels: [String: Float], outputs: [OutputDevice], baselines: [String: Float],
                   raiseableOutputs: Set<String>, nativeCallIDs: Set<String> = [],
                   completion: @escaping (Result<Set<String>, Error>) -> Void) {
        queue.async {
            let result = Result {
                var limited: Set<String> = []
                let defaultOutput = Hardware.defaultOutput
                for output in outputs {
                    let routed = self.routes.filter { $0.value.deviceUID == output.uid }
                    let requested = routed.keys.compactMap { levels[$0] }.max() ?? 0
                    let muted = Hardware.outputMuted(output.id)
                    let actual = try self.updateVolume(on: output, requested: requested, baseline: baselines[output.uid],
                                                       canRaise: !muted && raiseableOutputs.contains(output.uid)) { volume in
                        for (id, route) in routed {
                            route.setGain(self.playbackGain(levels[id] ?? 0, on: output, hardwareVolume: volume))
                        }
                    }
                    var monitoredIDs = Set(routed.keys)
                    if output.id == defaultOutput { monitoredIDs.formUnion(nativeCallIDs) }
                    if muted {
                        limited.formUnion(monitoredIDs.filter { (levels[$0] ?? 0) > 0 })
                    } else if let actual {
                        limited.formUnion(monitoredIDs.filter { (levels[$0] ?? 0) > actual + 0.01 })
                    }
                }
                return limited
            }
            DispatchQueue.main.async { completion(result) }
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
                try self.routes[id]?.stop()
                self.routes.removeValue(forKey: id)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
    func stopAll(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            var failure: Error?
            for output in Hardware.devices where self.managedVolumes[output.uid] != nil {
                do {
                    _ = try self.updateVolume(on: output, requested: 0, canRaise: false) { _ in }
                } catch { failure = error }
            }
            if let failure {
                DispatchQueue.main.async { completion(.failure(failure)) }
                return
            }
            for id in Array(self.routes.keys) {
                do {
                    try self.routes[id]?.stop()
                    self.routes.removeValue(forKey: id)
                } catch { failure = error }
            }
            if failure == nil { self.externallyAdjustedOutputs.removeAll() }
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
        RouteSnapshot(processes: route.processIDs, deviceUID: route.deviceUID, running: route.isRunning, peak: route.peak)
    }
}
