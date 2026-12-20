import AppKit
import Combine
import CoreAudio
import SwiftUI

@main struct SoundChannelsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--diagnose") {
            let report: [String: Any] = [
                "defaultOutput": Hardware.defaultOutput,
                "devices": Hardware.devices.map { ["id": $0.id, "uid": $0.uid, "name": $0.name, "builtIn": $0.isBuiltIn, "bluetooth": $0.isBluetooth] as [String: Any] },
                "applications": Hardware.listApplications(includeInactiveOutputs: true).map { ["id": $0.id, "name": $0.name, "processes": $0.processes, "playing": $0.playing, "usingInput": $0.usingInput, "outputs": Array($0.nativeOutputUIDs)] as [String: Any] }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
               let string = String(data: data, encoding: .utf8) {
                print(string)
            }
            exit(0)
        }
    }

    var body: some Scene {
        Settings { EmptyView() }
    }
}

private final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class FlippedVisualEffectView: NSVisualEffectView {
    override var isFlipped: Bool { true }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let panelWidth: CGFloat = 372

    lazy var model = AudioModel()
    lazy var preferences = AppPreferences()

    private var statusItem: NSStatusItem?
    private var panel: StatusPanel?
    private var hostingView: NSHostingView<MixerPanelView>?
    private var visualEffectView: FlippedVisualEffectView?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []
    private var statusRefreshScheduled = false
    private var lastMeasuredSize: CGSize = .zero
    private var lastStatusSymbol: String?
    private var lastStatusTitle: String?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        preferences.applyAppearance()
        setupStatusItem()

        model.objectWillChange
            .sink { [weak self] _ in self?.scheduleStatusRefresh() }
            .store(in: &cancellables)
        preferences.objectWillChange
            .sink { [weak self] _ in self?.scheduleStatusRefresh() }
            .store(in: &cancellables)

        if preferences.initialControlMode != .global {
            model.setMode(preferences.initialControlMode)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        removeMonitors()
        model.prepareToTerminate { sender.reply(toApplicationShouldTerminate: $0) }
        return .terminateLater
    }

    private func scheduleStatusRefresh() {
        guard !statusRefreshScheduled else { return }
        statusRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.statusRefreshScheduled = false
            self.updateStatusItem()
            self.updatePanelAppearanceAndBorder()
        }
    }

    private func updatePanelAppearanceAndBorder() {
        guard let panel, let effect = visualEffectView else { return }
        let targetAppearance = preferences.appearance.nsAppearance
        if panel.appearance?.name != targetAppearance?.name {
            panel.appearance = targetAppearance
        }
        let isDark = effect.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let border = isDark
            ? NSColor.white.withAlphaComponent(0.14).cgColor
            : NSColor.white.withAlphaComponent(0.55).cgColor
        effect.layer?.borderColor = border
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        statusItem = item
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let (level, muted) = model.menuBarVolume
        let symbol = preferences.menuBarIcon.symbolName(volume: level, muted: muted)
        let title = (preferences.showMenuBarVolume && level != nil)
            ? " \(Int(((level ?? 0) * 100).rounded()))%"
            : ""
        guard symbol != lastStatusSymbol || title != lastStatusTitle else { return }
        lastStatusSymbol = symbol
        lastStatusTitle = title

        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: preferences.strings.appName)
        image?.isTemplate = true
        button.image = image
        if !title.isEmpty {
            button.title = title
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.imagePosition = .imageLeading
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
    }

    @objc private func togglePanel() {
        if panel?.isVisible == true {
            closePanel()
        } else {
            showPanel()
        }
    }

    private func ensurePanel() -> StatusPanel {
        if let panel { return panel }
        let initialRect = NSRect(x: 0, y: 0, width: Self.panelWidth, height: 220)
        let panel = StatusPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let effect = FlippedVisualEffectView(frame: initialRect)
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.autoresizingMask = [.width, .height]
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1

        let hosting = NSHostingView(rootView: MixerPanelView(
            model: model,
            preferences: preferences,
            onSizeChange: { [weak self] size in
                guard size.width > 0, size.height > 0 else { return }
                DispatchQueue.main.async { self?.resizePanel(to: size) }
            }
        ))
        hosting.frame = effect.bounds
        hosting.autoresizingMask = [.width, .height]
        effect.addSubview(hosting)

        panel.contentView = effect
        self.panel = panel
        self.hostingView = hosting
        self.visualEffectView = effect
        updatePanelAppearanceAndBorder()
        return panel
    }

    private func showPanel() {
        let panel = ensurePanel()
        updatePanelAppearanceAndBorder()
        model.refresh()

        let rawHeight: CGFloat
        if lastMeasuredSize.height > 0 {
            rawHeight = lastMeasuredSize.height
        } else if let hosting = hostingView {
            hosting.layoutSubtreeIfNeeded()
            rawHeight = hosting.fittingSize.height
        } else {
            rawHeight = 220
        }
        let height = max(160, ceil(rawHeight))

        position(panel: panel, width: Self.panelWidth, height: height)
        panel.makeKeyAndOrderFront(nil)

        removeMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.preferences.isPinned else { return }
                self.closePanel()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.panel?.isVisible == true else { return false }
                if keyCode == 53 {
                    if self.preferences.showingSettings {
                        self.preferences.showingSettings = false
                    } else {
                        self.closePanel()
                    }
                    return true
                }
                if flags == .command, let chars {
                    switch chars {
                    case ",":
                        self.preferences.refreshLaunchAtLoginStatus()
                        self.preferences.showingSettings.toggle()
                        return true
                    case "r":
                        self.model.refresh()
                        return true
                    case "q":
                        if !self.model.switchingMode && !self.model.changingOutput {
                            self.model.quit()
                        }
                        return true
                    default:
                        break
                    }
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    private func closePanel() {
        removeMonitors()
        panel?.orderOut(nil)
        preferences.isPinned = false
        preferences.showingSettings = false
    }

    private func removeMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func position(panel: StatusPanel, width: CGFloat, height: CGFloat) {
        let buttonWindowFrame = statusItem?.button?.window?.frame
        let screen = statusItem?.button?.window?.screen ?? NSScreen.main
        var originX: CGFloat
        var topY: CGFloat

        if let buttonFrame = buttonWindowFrame {
            originX = buttonFrame.midX - width / 2
            topY = buttonFrame.minY - 6
        } else if let visible = screen?.visibleFrame {
            originX = visible.maxX - width - 12
            topY = visible.maxY - 6
        } else {
            originX = 0
            topY = height
        }

        if let visible = screen?.visibleFrame.insetBy(dx: 8, dy: 8) {
            originX = max(visible.minX, min(originX, visible.maxX - width))
            topY = min(topY, visible.maxY)
            let originY = max(visible.minY, topY - height)
            panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        } else {
            panel.setFrame(NSRect(x: originX, y: topY - height, width: width, height: height), display: true)
        }
    }

    private func resizePanel(to size: CGSize) {
        guard size.height > 0 else { return }
        lastMeasuredSize = size

        let width = Self.panelWidth
        let height = max(160, ceil(size.height))
        guard let panel, abs(panel.frame.width - width) > 0.5 || abs(panel.frame.height - height) > 0.5 else { return }

        let screen = panel.screen ?? statusItem?.button?.window?.screen ?? NSScreen.main
        let topY: CGFloat
        if let buttonFrame = statusItem?.button?.window?.frame {
            topY = buttonFrame.minY - 6
        } else {
            topY = panel.frame.maxY
        }

        var originX = panel.frame.minX
        var originY = topY - height
        if let visible = screen?.visibleFrame.insetBy(dx: 8, dy: 8) {
            originX = max(visible.minX, min(originX, visible.maxX - width))
            originY = max(visible.minY, originY)
        }
        let targetFrame = NSRect(x: originX, y: originY, width: width, height: height)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            panel.setFrame(targetFrame, display: panel.isVisible)
        }
    }
}

struct SegmentedTabBar<Item: Identifiable & Equatable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var tabNamespace
    let items: [Item]
    @Binding var selection: Item
    let skin: AppSkin
    var prominent = false
    var disabled = false
    let title: (Item) -> String

    @State private var animatedSelection: Item

    init(
        items: [Item],
        selection: Binding<Item>,
        skin: AppSkin,
        prominent: Bool = false,
        disabled: Bool = false,
        title: @escaping (Item) -> String
    ) {
        self.items = items
        self._selection = selection
        self.skin = skin
        self.prominent = prominent
        self.disabled = disabled
        self.title = title
        self._animatedSelection = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: prominent ? 10 : 8, style: .continuous)
        HStack(spacing: 3) {
            ForEach(items) { item in
                let isSelected = animatedSelection == item
                SegmentedTabButton(
                    label: title(item),
                    selected: isSelected,
                    skin: skin,
                    prominent: prominent,
                    disabled: disabled,
                    namespace: tabNamespace
                ) {
                    selection = item
                    withAnimation(.snappy(duration: 0.18, extraBounce: 0)) {
                        animatedSelection = item
                    }
                }
            }
        }
        .padding(3)
        .background {
            trackShape.fill(
                colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.06)
            )
        }
        .onChange(of: selection) { _, next in
            if animatedSelection != next {
                withAnimation(.snappy(duration: 0.18, extraBounce: 0)) {
                    animatedSelection = next
                }
            }
        }
    }
}

private struct SegmentedTabButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let selected: Bool
    let skin: AppSkin
    let prominent: Bool
    let disabled: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        let pillShape = RoundedRectangle(cornerRadius: prominent ? 7.5 : 6, style: .continuous)
        Button(action: action) {
            Text(label)
                .font((prominent ? Font.subheadline : Font.caption).weight(selected ? .semibold : .medium))
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, prominent ? 6 : 4.5)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
                .background {
                    if selected {
                        pillShape
                            .fill(selectedFill)
                            .overlay {
                                if !prominent {
                                    pillShape.strokeBorder(
                                        skin.color.opacity(colorScheme == .dark ? 0.45 : 0.35),
                                        lineWidth: 1
                                    )
                                }
                            }
                            .matchedGeometryEffect(id: "activePill", in: namespace)
                    } else if hovered && !disabled {
                        pillShape.fill(Color.primary.opacity(0.05))
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var selectedFill: Color {
        if prominent {
            return skin.color
        }
        return colorScheme == .dark ? skin.color.opacity(0.28) : Color.white.opacity(0.95)
    }

    private var foregroundColor: Color {
        if selected {
            return prominent ? .white : (colorScheme == .dark ? .white : skin.color)
        }
        return .secondary
    }
}

struct PanelCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let skin: AppSkin
    var padding: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content()
            .padding(padding)
            .background {
                ZStack {
                    shape.fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.76))
                    shape.fill(skin.color.opacity(colorScheme == .dark ? 0.05 : 0.03))
                }
            }
            .overlay {
                shape.strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.72),
                    lineWidth: 1
                )
            }
    }
}

struct PanelActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    var title: String? = nil
    let systemImage: String
    var active = false
    let skin: AppSkin
    var disabled = false
    var action: () -> Void

    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.medium))
                if let title {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(active ? skin.color : .primary.opacity(disabled ? 0.4 : 0.85))
            .padding(.horizontal, title == nil ? 8 : 10)
            .frame(height: 28)
            .background {
                shape.fill(backgroundColor)
            }
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
    }

    private var backgroundColor: Color {
        if active {
            return skin.color.opacity(colorScheme == .dark ? 0.24 : 0.14)
        }
        if hovered && !disabled {
            return colorScheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.92)
        }
        return colorScheme == .dark ? Color.white.opacity(0.07) : Color.white.opacity(0.58)
    }

    private var borderColor: Color {
        if active {
            return skin.color.opacity(0.55)
        }
        return colorScheme == .dark ? Color.white.opacity(0.1) : Color.black.opacity(0.06)
    }
}

struct MuteIconButton: View {
    let muted: Bool
    let label: String
    var action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.subheadline)
                .foregroundStyle(muted ? Color.secondary : Color.primary.opacity(0.85))
                .frame(width: 24, height: 24)
                .background {
                    if hovered {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
    }
}

struct MixerPanelView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: AudioModel
    @ObservedObject var preferences: AppPreferences
    var onSizeChange: (CGSize) -> Void = { _ in }

    private var strings: AppStrings { preferences.strings }

    var body: some View {
        Group {
            if preferences.showingSettings {
                SettingsView(model: model, preferences: preferences) {
                    preferences.showingSettings = false
                }
            } else {
                mainContent
            }
        }
        .padding(14)
        .frame(width: 372)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            LinearGradient(
                colors: [preferences.skin.color.opacity(colorScheme == .dark ? 0.14 : 0.08), .clear],
                startPoint: .top,
                endPoint: .center
            )
        }
        .tint(preferences.skin.color)
        .preferredColorScheme(preferences.appearance.colorScheme)
        .onGeometryChange(for: CGSize.self, of: \.size, action: onSizeChange)
    }

    private var mainContent: some View {
        let activeMode = model.displayedMode
        let showingIndependent = activeMode != .global
        return VStack(alignment: .leading, spacing: 12) {
            SegmentedTabBar(
                items: ControlMode.allCases,
                selection: Binding(
                    get: { model.displayedMode },
                    set: { next in
                        model.setMode(next)
                        preferences.recordUserSelectedMode(next)
                    }
                ),
                skin: preferences.skin,
                prominent: true,
                disabled: model.switchingMode || model.changingOutput,
                title: { strings.modeTitle($0) }
            )
            .accessibilityLabel(strings.controlModeLabel)

            VStack(alignment: .leading, spacing: 12) {
                primaryCard(showingIndependent: showingIndependent)

                if showingIndependent && !model.showSwitchingIndicator {
                    switch activeMode {
                    case .channels:
                        VStack(spacing: 10) {
                            ForEach(AudioChannel.allCases) { channel in
                                ChannelRow(channel: channel, model: model, preferences: preferences)
                            }
                        }
                        .disabled(model.changingOutput)
                        if !model.applications.isEmpty {
                            ChannelAssignmentBar(model: model, preferences: preferences)
                                .disabled(model.changingOutput)
                        }
                    case .perApp:
                        if model.applications.isEmpty {
                            PanelCard(skin: preferences.skin) {
                                Text(strings.emptyAppsPrompt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        } else if model.applications.count <= 4 {
                            VStack(spacing: 10) {
                                ForEach(model.applications) { app in
                                    AppRow(app: app, model: model, preferences: preferences)
                                }
                            }
                            .disabled(model.changingOutput)
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 10) {
                                    ForEach(model.applications) { app in
                                        AppRow(app: app, model: model, preferences: preferences)
                                    }
                                }
                                .padding(.trailing, 2)
                            }
                            .frame(height: 340)
                            .disabled(model.changingOutput)
                        }
                    case .global:
                        EmptyView()
                    }
                }

                if let error = model.error {
                    PanelCard(skin: .coralRose, padding: 10) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                            HStack(spacing: 8) {
                                PanelActionButton(title: strings.openPrivacy, systemImage: "lock.shield", skin: .coralRose) {
                                    model.openPrivacy()
                                }
                                Spacer()
                                PanelActionButton(title: strings.dismiss, systemImage: "xmark", skin: .coralRose) {
                                    model.error = nil
                                }
                            }
                        }
                    }
                }

                bottomBar
            }
            .transaction { $0.animation = nil }
        }
    }

    private func primaryCard(showingIndependent: Bool) -> some View {
        PanelCard(skin: preferences.skin) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(strings.outputDevice)
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 8)
                    Picker(strings.outputDevice, selection: Binding(
                        get: { model.defaultOutput },
                        set: { model.setDefaultOutput($0) }
                    )) {
                        ForEach(model.devices) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 210, alignment: .trailing)
                    .disabled(model.switchingMode || model.changingOutput)
                }

                if model.showSwitchingIndicator {
                    HStack {
                        Spacer()
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(strings.switchingModeLabel)
                        Spacer()
                    }
                    .padding(.vertical, 2)
                } else if showingIndependent {
                    Divider().opacity(0.6)
                    HStack {
                        Text(strings.callProtection)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Toggle(strings.callProtection, isOn: Binding(
                            get: { model.callProtection },
                            set: { model.setCallProtection($0) }
                        ))
                        .toggleStyle(ClearSwitchStyle(showsLabel: false, accentColor: preferences.skin.color))
                        .disabled(model.switchingMode || model.changingOutput)
                    }
                    if let callNotice {
                        Text(callNotice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                    }
                } else if model.masterVolumeAvailable {
                    let masterMuted = model.masterVolume <= 0.001
                    HStack(spacing: 10) {
                        MuteIconButton(
                            muted: masterMuted,
                            label: strings.muteLabel(muted: masterMuted, target: strings.masterVolumeLabel)
                        ) {
                            model.toggleMasterMute()
                        }
                        VolumeSlider(
                            value: Binding(get: { model.masterVolume }, set: { model.setMasterVolume($0) }),
                            accentColor: preferences.skin.nsColor,
                            isMuted: masterMuted,
                            onEditingChanged: { model.adjustingMasterVolume = $0 }
                        )
                        .frame(height: 20)
                        .accessibilityLabel(strings.masterVolumeLabel)
                        Text("\(Int((model.masterVolume * 100).rounded()))%")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(masterMuted ? .tertiary : .secondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                } else {
                    Text(strings.deviceControlsVolume)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            PanelActionButton(
                title: strings.settingsButton,
                systemImage: "gearshape",
                skin: preferences.skin
            ) {
                preferences.refreshLaunchAtLoginStatus()
                preferences.showingSettings = true
            }
            .help("\(strings.settingsButton) (⌘,)")

            PanelActionButton(
                systemImage: "arrow.clockwise",
                skin: preferences.skin
            ) {
                model.refresh()
            }
            .help(strings.refreshTooltip)
            .accessibilityLabel(strings.refreshAudio)

            PanelActionButton(
                systemImage: preferences.isPinned ? "pin.fill" : "pin",
                active: preferences.isPinned,
                skin: preferences.skin
            ) {
                preferences.isPinned.toggle()
            }
            .help(strings.pinTooltip(pinned: preferences.isPinned))
            .accessibilityLabel(strings.pinTooltip(pinned: preferences.isPinned))

            Spacer()

            PanelActionButton(
                title: strings.quitButton,
                systemImage: "power",
                skin: preferences.skin,
                disabled: model.switchingMode || model.changingOutput
            ) {
                model.quit()
            }
            .help("\(strings.quitApp) (⌘Q)")
        }
    }

    private var callNotice: String? {
        if model.callProtection && model.defaultOutputIsBluetooth {
            return strings.bluetoothNotice
        }
        if !model.callProtection && model.usesMicrophone {
            return strings.callDuckingNotice
        }
        return nil
    }
}

struct ChannelRow: View {
    let channel: AudioChannel
    @ObservedObject var model: AudioModel
    @ObservedObject var preferences: AppPreferences

    private var strings: AppStrings { preferences.strings }
    private var setting: AppSetting { model.channelSetting(channel) }
    private var channelApps: [AudioApplication] { model.applications(in: channel) }

    private var status: String? {
        if channelApps.contains(where: { model.starting.contains($0.id) }) {
            return strings.statusSwitching
        }
        let failedCount = channelApps.filter { model.failures.contains($0.id) }.count
        if failedCount > 0 {
            return failedCount == channelApps.count ? strings.statusUnavailable : strings.statusPartiallyUnavailable
        }
        if channelApps.contains(where: { model.limited.contains($0.id) }) {
            return strings.statusAtSystemVolume
        }
        return nil
    }

    private var summary: String {
        guard !channelApps.isEmpty else { return strings.channelEmpty(channel) }
        let ordered = channelApps.filter { $0.playing || $0.isCallActive } +
            channelApps.filter { !$0.playing && !$0.isCallActive }
        let names = ordered.prefix(3).map(\.name).joined(separator: "、")
        if ordered.count > 3 {
            return strings.summaryMore(names, total: ordered.count)
        }
        return names
    }

    var body: some View {
        let title = strings.channelTitle(channel)
        PanelCard(skin: preferences.skin) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(preferences.skin.color.opacity(0.15))
                        .frame(width: 26, height: 26)
                        .overlay {
                            Image(systemName: channel.systemImage)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(preferences.skin.color)
                                .accessibilityHidden(true)
                        }
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let status {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                }
                HStack(spacing: 10) {
                    MuteIconButton(
                        muted: setting.muted,
                        label: strings.muteLabel(muted: setting.muted, target: title)
                    ) {
                        model.setChannelMuted(channel)
                    }
                    VolumeSlider(
                        value: Binding(get: { setting.volume }, set: { model.setChannelVolume(channel, $0) }),
                        accentColor: preferences.skin.nsColor,
                        isMuted: setting.muted
                    )
                    .frame(height: 20)
                    .accessibilityLabel(strings.volumeLabel(for: title))
                    Text("\(Int((setting.volume * 100).rounded()))%")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(setting.muted ? .tertiary : .secondary)
                        .frame(width: 38, alignment: .trailing)
                }
                if preferences.showOutputPicker || !setting.outputUID.isEmpty {
                    HStack(spacing: 8) {
                        Text(strings.outputTo)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Picker(strings.outputTo, selection: Binding(
                            get: { setting.outputUID },
                            set: { model.setChannelOutput(channel, $0) }
                        )) {
                            Text(strings.followDefault).tag("")
                            ForEach(model.devices) { device in
                                Text(device.name).tag(device.uid)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

struct ChannelAssignmentBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: AudioModel
    @ObservedObject var preferences: AppPreferences

    private var strings: AppStrings { preferences.strings }

    var body: some View {
        HStack {
            Text(model.channelOverrides.isEmpty
                 ? strings.autoAssignHint
                 : strings.manualOverrideCount(model.channelOverrides.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Menu {
                ForEach(model.applications) { app in
                    let current = model.channel(for: app)
                    let isManual = model.channelOverrides[app.id] != nil
                    Button(strings.assignMenuItem(appName: app.name, current: current, isManual: isManual)) {
                        model.setChannelOverride(app, to: current.opposite)
                    }
                }
                if !model.channelOverrides.isEmpty {
                    Divider()
                    Button(strings.resetAutoAssign) {
                        model.clearChannelOverrides()
                    }
                }
            } label: {
                Text(strings.assignMenuTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(preferences.skin.color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(
                        preferences.skin.color.opacity(colorScheme == .dark ? 0.2 : 0.12),
                        in: Capsule()
                    )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 4)
    }
}

struct AppRow: View {
    let app: AudioApplication
    @ObservedObject var model: AudioModel
    @ObservedObject var preferences: AppPreferences

    private var strings: AppStrings { preferences.strings }
    private var setting: AppSetting { model.setting(app.id) }
    private var status: String? {
        if model.starting.contains(app.id) { return strings.statusSwitching }
        if model.failures.contains(app.id) { return strings.statusUnavailable }
        if model.limited.contains(app.id) { return strings.statusAtSystemVolume }
        return nil
    }

    var body: some View {
        PanelCard(skin: preferences.skin) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if let icon = app.icon {
                        Image(nsImage: icon).resizable().frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "app.fill").font(.title2).frame(width: 24, height: 24)
                    }
                    Text(app.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let status {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                }
                HStack(spacing: 10) {
                    MuteIconButton(
                        muted: setting.muted,
                        label: strings.muteLabel(muted: setting.muted)
                    ) {
                        model.setMuted(app)
                    }
                    VolumeSlider(
                        value: Binding(get: { setting.volume }, set: { model.setVolume(app, $0) }),
                        accentColor: preferences.skin.nsColor,
                        isMuted: setting.muted
                    )
                    .frame(height: 20)
                    .accessibilityLabel(strings.volumeLabel(for: app.name))
                    Text("\(Int((setting.volume * 100).rounded()))%")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(setting.muted ? .tertiary : .secondary)
                        .frame(width: 38, alignment: .trailing)
                }
                if preferences.showOutputPicker || !setting.outputUID.isEmpty {
                    HStack(spacing: 8) {
                        Text(strings.outputTo)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Picker(strings.outputTo, selection: Binding(
                            get: { setting.outputUID },
                            set: { model.setOutput(app, $0) }
                        )) {
                            Text(strings.followDefault).tag("")
                            ForEach(model.devices) { device in
                                Text(device.name).tag(device.uid)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AudioModel
    @ObservedObject var preferences: AppPreferences
    var onBack: () -> Void

    private var strings: AppStrings { preferences.strings }
    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.4"
        return "v\(version)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                PanelActionButton(title: strings.back, systemImage: "chevron.left", skin: preferences.skin) {
                    onBack()
                }
                Spacer()
                Text(strings.settingsTitle)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                PanelActionButton(title: strings.resetDefaults, systemImage: "arrow.counterclockwise", skin: preferences.skin) {
                    preferences.resetToDefaults()
                }
            }

            // Appearance & Skin
            PanelCard(skin: preferences.skin) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(strings.sectionAppearance)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(strings.appearanceLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SegmentedTabBar(
                            items: AppearanceMode.allCases,
                            selection: Binding(get: { preferences.appearance }, set: { preferences.setAppearance($0) }),
                            skin: preferences.skin,
                            title: { strings.appearanceTitle($0) }
                        )
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(strings.languageLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SegmentedTabBar(
                            items: AppLanguage.allCases,
                            selection: Binding(get: { preferences.language }, set: { preferences.setLanguage($0) }),
                            skin: preferences.skin,
                            title: { strings.languageTitle($0) }
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(strings.skinLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                            ForEach(AppSkin.allCases) { skin in
                                let selected = preferences.skin == skin
                                Button {
                                    preferences.setSkin(skin)
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(skin.color)
                                            .frame(width: 10, height: 10)
                                        Text(strings.skinTitle(skin))
                                            .font(.caption.weight(selected ? .semibold : .regular))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 6)
                                    .background {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(selected ? skin.color.opacity(0.18) : Color.secondary.opacity(0.08))
                                    }
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(selected ? skin.color.opacity(0.65) : .clear, lineWidth: 1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // Menu Bar
            PanelCard(skin: preferences.skin) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(strings.sectionMenuBar)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(strings.iconStyleLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SegmentedTabBar(
                            items: MenuBarIconStyle.allCases,
                            selection: Binding(get: { preferences.menuBarIcon }, set: { preferences.setMenuBarIcon($0) }),
                            skin: preferences.skin,
                            title: { strings.menuBarIconTitle($0) }
                        )
                    }

                    HStack {
                        Text(strings.showMenuBarVolume)
                            .font(.subheadline)
                        Spacer()
                        Toggle(strings.showMenuBarVolume, isOn: Binding(
                            get: { preferences.showMenuBarVolume },
                            set: { preferences.setShowMenuBarVolume($0) }
                        ))
                        .toggleStyle(ClearSwitchStyle(showsLabel: false, accentColor: preferences.skin.color))
                    }
                }
            }

            // General & Panel
            PanelCard(skin: preferences.skin) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(strings.sectionGeneral)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(strings.startupModeLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SegmentedTabBar(
                            items: StartupMode.allCases,
                            selection: Binding(get: { preferences.startupMode }, set: { preferences.setStartupMode($0) }),
                            skin: preferences.skin,
                            title: { strings.startupModeTitle($0) }
                        )
                    }

                    HStack {
                        Text(strings.showOutputPickerLabel)
                            .font(.subheadline)
                        Spacer()
                        Toggle(strings.showOutputPickerLabel, isOn: Binding(
                            get: { preferences.showOutputPicker },
                            set: { preferences.setShowOutputPicker($0) }
                        ))
                        .toggleStyle(ClearSwitchStyle(showsLabel: false, accentColor: preferences.skin.color))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(strings.launchAtLoginLabel)
                                .font(.subheadline)
                            Spacer()
                            Toggle(strings.launchAtLoginLabel, isOn: Binding(
                                get: { preferences.launchAtLogin },
                                set: { preferences.setLaunchAtLogin($0) }
                            ))
                            .toggleStyle(ClearSwitchStyle(showsLabel: false, accentColor: preferences.skin.color))
                        }
                        if let error = preferences.launchAtLoginError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineSpacing(2)
                        }
                    }
                }
            }

            HStack {
                Text("\(strings.appName) \(appVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(strings.recordingPermissionButton) {
                    model.openPrivacy()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(preferences.skin.color)
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
    }
}

struct ClearSwitchStyle: ToggleStyle {
    var showsLabel = true
    var accentColor: Color = .blue

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                if showsLabel { configuration.label }
                Capsule()
                    .fill(configuration.isOn ? accentColor : Color.secondary.opacity(0.28))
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
