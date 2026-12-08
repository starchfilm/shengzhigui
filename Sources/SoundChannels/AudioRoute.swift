import AVFoundation
import CoreAudio
import AudioBridge

final class AudioRoute {
    private var tap: AudioObjectID = 0
    private var aggregate: AudioObjectID = 0
    private var captureDevice: AudioObjectID = 0
    private var ioProc: AudioDeviceIOProcID?
    private var captureStarted = false
    private var bridge: OpaquePointer?
    private var engine: AVAudioEngine?
    private var source: AVAudioSourceNode?
    private var inputSampleRate: Float64 = 0
    private var currentGain: Float
    let tapOutputUID: String?
    let processIDs: [AudioObjectID]
    private var outputDevice: OutputDevice
    var deviceUID: String { outputDevice.uid }
    var isRunning: Bool { engine?.isRunning == true }

    var peak: Float { bridge.map(SCBridgePeak) ?? 0 }
    var received: UInt64 { bridge.map(SCBridgeReceived) ?? 0 }
    func setGain(_ value: Float) {
        currentGain = value
        if let bridge { SCBridgeSetGain(bridge, value) }
    }

    init(app: AudioApplication, device: OutputDevice, gain: Float, tapOutputUID: String? = nil) throws {
        self.tapOutputUID = tapOutputUID
        processIDs = app.processes.sorted()
        outputDevice = device
        currentGain = gain
        do {
            let format = try Self.makeTap(for: app, tapOutputUID: tapOutputUID, tap: &tap, aggregate: &aggregate)
            captureDevice = aggregate
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32, format.mSampleRate > 0 else {
                throw AudioFailure(operation: "音频格式不受支持", status: kAudioFormatUnsupportedDataFormatError)
            }
            inputSampleRate = format.mSampleRate
            let (engine, source, bridge) = try Self.makeEngine(for: device, inputRate: inputSampleRate,
                                                               existingBridge: nil, gain: gain)
            self.engine = engine
            self.source = source
            self.bridge = bridge
            try check(AudioDeviceCreateIOProcID(captureDevice, { device, now, input, inputTime, output, outputTime, context in
                SCBridgeCapture(device, now, input, inputTime, output, outputTime, context)
            }, UnsafeMutableRawPointer(bridge), &ioProc), "连接应用音频")
            try check(AudioDeviceStart(captureDevice, ioProc), "启动应用音频")
            captureStarted = true
        } catch {
            try? stop()
            throw error
        }
    }

    private static func makeTap(for app: AudioApplication, tapOutputUID: String?,
                                tap: inout AudioObjectID, aggregate: inout AudioObjectID) throws -> AudioStreamBasicDescription {
        let description: CATapDescription
        if let tapOutputUID {
            description = CATapDescription(processes: app.processes, deviceUID: tapOutputUID, stream: 0)
        } else if app.id == "com.blackmagic-design.DaVinciResolve" {
            // Resolve's explicit hardware output needs a device-stream tap.
            // Capture its native device, independently of the relay destination.
            let nativeUIDs = Set(app.processes.flatMap(Hardware.outputUIDs))
            guard nativeUIDs.count == 1, let nativeUID = nativeUIDs.first else {
                throw AudioFailure(operation: "无法确定达芬奇的监听设备，请先播放音频再开启控制", status: kAudioHardwareUnsupportedOperationError)
            }
            description = CATapDescription(processes: app.processes, deviceUID: nativeUID, stream: 0)
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: app.processes)
        }
        description.name = "声之轨 · \(app.name)"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tap), "建立应用音频通道")
        let format = try Hardware.value(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        // A tap-only device avoids opening the headset microphone or changing its Bluetooth mode.
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "声之轨 · \(app.name)",
            kAudioAggregateDeviceUIDKey: "SoundChannels.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                              kAudioSubTapDriftCompensationKey: true]]
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), "建立音频处理设备")
        return format
    }

    private static func makeEngine(for device: OutputDevice, inputRate: Float64,
                                   existingBridge: OpaquePointer?, gain: Float) throws -> (AVAudioEngine, AVAudioSourceNode, OpaquePointer) {
        let engine = AVAudioEngine()
        guard let unit = engine.outputNode.audioUnit else { throw AudioFailure(operation: "打开输出设备", status: -1) }
        var outputID = device.id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outputID, UInt32(MemoryLayout.size(ofValue: outputID))), "选择输出设备")
        let outputRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard outputRate > 0 else {
            throw AudioFailure(operation: "准备音频缓冲", status: -1)
        }
        let bridge: OpaquePointer
        let ownsBridge: Bool
        if let existingBridge {
            guard SCBridgeSetOutputRate(existingBridge, outputRate) else {
                throw AudioFailure(operation: "更新音频缓冲采样率", status: -1)
            }
            bridge = existingBridge
            ownsBridge = false
        } else {
            guard let created = SCBridgeCreate(inputRate, outputRate) else {
                throw AudioFailure(operation: "准备音频缓冲", status: -1)
            }
            bridge = created
            ownsBridge = true
        }
        guard let renderFormat = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 2) else {
            if ownsBridge { SCBridgeDestroy(bridge) }
            throw AudioFailure(operation: "准备音频缓冲", status: -1)
        }
        SCBridgeSetGain(bridge, gain)
        let node = AVAudioSourceNode(format: renderFormat) { _, _, frames, buffers in
            SCBridgeRender(bridge, buffers, frames)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: renderFormat)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.stop()
            engine.detach(node)
            if ownsBridge { SCBridgeDestroy(bridge) }
            throw error
        }
        return (engine, node, bridge)
    }

    func switchOutput(to device: OutputDevice) throws {
        guard device.uid != deviceUID else { return }
        guard let bridge else {
            throw AudioFailure(operation: "切换输出设备", status: -1)
        }
        let previousDevice = outputDevice
        engine?.stop()
        if let source { engine?.detach(source) }
        source = nil
        engine = nil
        do {
            let (nextEngine, nextSource, _) = try Self.makeEngine(for: device, inputRate: inputSampleRate,
                                                                 existingBridge: bridge, gain: currentGain)
            engine = nextEngine
            source = nextSource
            outputDevice = device
        } catch {
            if let (restoredEngine, restoredSource, _) = try? Self.makeEngine(for: previousDevice, inputRate: inputSampleRate,
                                                                              existingBridge: bridge, gain: currentGain) {
                engine = restoredEngine
                source = restoredSource
            }
            throw error
        }
    }

    func stop() throws {
        var firstError: Error?
        func record(_ status: OSStatus, _ operation: String) {
            guard status != noErr,
                  status != kAudioHardwareBadObjectError,
                  status != kAudioHardwareBadDeviceError else { return }
            if firstError == nil {
                firstError = AudioFailure(operation: operation, status: status)
            }
        }
        if let ioProc {
            if captureStarted {
                record(AudioDeviceStop(captureDevice, ioProc), "停止应用音频采集")
                captureStarted = false
            }
            record(AudioDeviceDestroyIOProcID(captureDevice, ioProc), "释放应用音频回调")
            self.ioProc = nil
        }
        if aggregate != 0 {
            record(AudioHardwareDestroyAggregateDevice(aggregate), "释放应用音频设备")
            aggregate = 0
        }
        captureDevice = 0
        if tap != 0 {
            record(AudioHardwareDestroyProcessTap(tap), "释放应用音频通道")
            tap = 0
        }
        engine?.stop()
        if let source { engine?.detach(source) }
        source = nil
        engine = nil
        if let bridge {
            SCBridgeDestroy(bridge)
            self.bridge = nil
        }
        if let firstError { throw firstError }
    }

    deinit { try? stop() }
}
