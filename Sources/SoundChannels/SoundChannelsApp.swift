import SwiftUI
import CoreAudio

@main struct SoundChannelsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() {
        if CommandLine.arguments.contains("--diagnose") {
            let report: [String: Any] = [
                "defaultOutput": Hardware.defaultOutput,
                "devices": Hardware.devices.map { ["id": $0.id, "uid": $0.uid, "name": $0.name, "builtIn": $0.isBuiltIn, "bluetooth": $0.isBluetooth] as [String: Any] },
                "applications": Hardware.listApplications(includeInactiveOutputs: true).map { ["id": $0.id, "name": $0.name, "processes": $0.processes, "playing": $0.playing, "usingInput": $0.usingInput, "outputs": Array($0.nativeOutputUIDs)] as [String: Any] }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), let string = String(data: data, encoding: .utf8) { print(string) }
            exit(0)
        }
    }
    var body: some Scene {
        MenuBarExtra("声之轨", systemImage: "speaker.wave.2.fill") {
            MixerView(model: delegate.model)
        }.menuBarExtraStyle(.window)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    // Both entry points share one audio controller and the same settings.
    lazy var model = AudioModel()
    private var mixerWindow: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        showMixerWindow()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMixerWindow()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.prepareToTerminate { sender.reply(toApplicationShouldTerminate: $0) }
        return .terminateLater
    }
    private func showMixerWindow() {
        if mixerWindow == nil {
            let hosting = NSHostingController(rootView: MixerView(model: model, onSizeChange: { [weak self] size in
                DispatchQueue.main.async { self?.resizeMixerWindow(to: size) }
            }))
            // Apply measured content sizes outside AppKit's constraint pass.
            hosting.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 164),
                                  styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.contentViewController = hosting
            window.title = "声之轨"
            window.isReleasedWhenClosed = false
            window.center()
            mixerWindow = window
        }
        guard let window = mixerWindow else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func resizeMixerWindow(to size: CGSize) {
        guard let window = mixerWindow else { return }
        let frame = window.frame
        let contentSize = CGSize(width: ceil(size.width), height: ceil(size.height))
        let measuredFrame = window.frameRect(forContentRect: CGRect(origin: .zero, size: contentSize))
        guard frame.size != measuredFrame.size else { return }
        var resizedFrame = frame
        resizedFrame.size = measuredFrame.size
        resizedFrame.origin.y = frame.maxY - measuredFrame.height
        if let bottom = window.screen?.visibleFrame.minY {
            resizedFrame.origin.y = max(bottom, resizedFrame.origin.y)
        }
        window.setFrame(resizedFrame, display: true)
    }
}

struct MixerView: View {
    @ObservedObject var model: AudioModel
    var onSizeChange: (CGSize) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "waveform.path").font(.title2).foregroundStyle(.tint)
                Text("声之轨").font(.headline)
                Spacer()
                Toggle("独立控制", isOn: Binding(get: { model.independent }, set: { model.setIndependent($0) }))
                    .font(.subheadline.weight(.medium))
                    .toggleStyle(ClearSwitchStyle())
                    .disabled(model.switchingMode || model.changingOutput)
            }

            Picker("输出设备", selection: Binding(get: { model.defaultOutput }, set: { model.setDefaultOutput($0) })) {
                ForEach(model.devices) { device in Text(device.name).tag(device.id) }
            }.disabled(model.switchingMode || model.changingOutput)

            if model.switchingMode {
                ProgressView().controlSize(.small).accessibilityLabel("正在切换音量模式")
            } else if model.independent {
                Divider()
                HStack {
                    Text("通话防压低").font(.subheadline)
                    Spacer()
                    Toggle("通话防压低", isOn: Binding(get: { model.callProtection }, set: { model.setCallProtection($0) }))
                        .toggleStyle(ClearSwitchStyle(showsLabel: false))
                        .disabled(model.switchingMode || model.changingOutput)
                }
                if let callNotice {
                    Text(callNotice).font(.caption).foregroundStyle(.secondary)
                }
                if model.applications.isEmpty {
                    Text("播放音频后，应用会出现在这里。")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 20)
                } else if model.applications.count <= 4 {
                    VStack(spacing: 8) {
                        ForEach(model.applications) { app in
                            AppRow(app: app, model: model)
                        }
                    }
                    .disabled(model.changingOutput)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.applications) { app in
                                AppRow(app: app, model: model)
                            }
                        }
                    }
                    .frame(height: 440)
                    .disabled(model.changingOutput)
                }
            } else if model.masterVolumeAvailable {
                HStack(spacing: 10) {
                    Image(systemName: model.masterVolume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(.secondary)
                    VolumeSlider(value: Binding(get: { model.masterVolume }, set: { model.setMasterVolume($0) }),
                                 onEditingChanged: { model.adjustingMasterVolume = $0 })
                        .frame(height: 20)
                        .accessibilityLabel("全局音量")
                    Text("\(Int((model.masterVolume * 100).rounded()))%")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            } else {
                Text("此设备的音量由设备本身控制").font(.caption).foregroundStyle(.secondary)
            }

            if let error = model.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    HStack {
                        Button("查看录制权限") { model.openPrivacy() }
                        Spacer()
                        Button("关闭提示") { model.error = nil }
                    }.font(.caption)
                }
            }

            HStack {
                Spacer()
                Button("退出") { model.quit() }
                    .disabled(model.switchingMode || model.changingOutput)
            }.font(.caption)
        }
        .padding(18)
        .frame(width: 390)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: \.size, action: onSizeChange)
    }

    private var callNotice: String? {
        if model.callProtection && model.defaultOutputIsBluetooth {
            return "蓝牙输出暂不支持通话防压低。"
        }
        if !model.callProtection && model.usesMicrophone {
            return "语音通话可能压低其他应用的声音。"
        }
        return nil
    }
}

struct AppRow: View {
    let app: AudioApplication
    @ObservedObject var model: AudioModel

    private var setting: AppSetting { model.setting(app.id) }
    private var status: String? {
        if model.starting.contains(app.id) { return "正在切换…" }
        if model.failures.contains(app.id) { return "控制不可用" }
        if model.limited.contains(app.id) { return "已达当前系统音量" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 24, height: 24) }
                else { Image(systemName: "app.fill").font(.title2).frame(width: 24) }
                Text(app.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                if let status { Text(status).font(.caption2).foregroundStyle(.secondary) }
            }
            HStack {
                Button { model.setMuted(app) } label: {
                    Image(systemName: setting.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 20)
                }.buttonStyle(.plain).accessibilityLabel(setting.muted ? "取消静音" : "静音")
                VolumeSlider(value: Binding(get: { setting.volume }, set: { model.setVolume(app, $0) }))
                    .frame(height: 20)
                    .accessibilityLabel("\(app.name)音量")
                Text("\(Int((setting.volume * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
            Picker("输出到", selection: Binding(get: { setting.outputUID }, set: { model.setOutput(app, $0) })) {
                Text("跟随默认设备").tag("")
                ForEach(model.devices) { device in Text(device.name).tag(device.uid) }
            }.font(.caption)
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ClearSwitchStyle: ToggleStyle {
    var showsLabel = true

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                if showsLabel { configuration.label }
                Capsule()
                    .fill(configuration.isOn ? Color.blue : Color.secondary.opacity(0.28))
                    .frame(width: 34, height: 20)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: 16, height: 16).padding(2)
                    }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: Binding(get: { configuration.isOn }, set: { configuration.isOn = $0 })) {
                configuration.label
            }.toggleStyle(.switch)
        }
    }
}
