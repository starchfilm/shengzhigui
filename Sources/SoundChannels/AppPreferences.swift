import AppKit
import Combine
import ServiceManagement
import SwiftUI

enum ResolvedLanguage {
    case zhHans
    case en
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans
    case en

    var id: Self { self }

    var resolved: ResolvedLanguage {
        switch self {
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
            return preferred.hasPrefix("zh") ? .zhHans : .en
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        }
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum AppSkin: String, CaseIterable, Identifiable {
    case classicBlue
    case auroraTeal
    case amberGold
    case irisViolet
    case coralRose
    case graphite

    var id: Self { self }

    private var rgb: (Double, Double, Double) {
        switch self {
        case .classicBlue: (0.00, 0.48, 1.00)
        case .auroraTeal: (0.08, 0.72, 0.65)
        case .amberGold: (0.95, 0.60, 0.05)
        case .irisViolet: (0.55, 0.36, 0.96)
        case .coralRose: (0.95, 0.27, 0.42)
        case .graphite: (0.42, 0.48, 0.56)
        }
    }

    var color: Color {
        let (r, g, b) = rgb
        return Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }

    var nsColor: NSColor {
        let (r, g, b) = rgb
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}

enum MenuBarIconStyle: String, CaseIterable, Identifiable {
    case speaker
    case waveform
    case sliders

    var id: Self { self }

    func symbolName(volume: Double?, muted: Bool) -> String {
        switch self {
        case .speaker:
            if muted || (volume ?? 1) <= 0.001 {
                return "speaker.slash.fill"
            }
            if let volume {
                if volume < 0.34 { return "speaker.wave.1.fill" }
                if volume < 0.68 { return "speaker.wave.2.fill" }
                return "speaker.wave.3.fill"
            }
            return "speaker.wave.2.fill"
        case .waveform:
            return "waveform.path"
        case .sliders:
            return "slider.horizontal.3"
        }
    }
}

enum StartupMode: String, CaseIterable, Identifiable {
    case global
    case standard
    case rememberLast

    var id: Self { self }
}

@MainActor final class AppPreferences: ObservableObject {
    private enum Keys {
        static let language = "SoundChannels.pref.language"
        static let appearance = "SoundChannels.pref.appearance"
        static let skin = "SoundChannels.pref.skin"
        static let menuBarIcon = "SoundChannels.pref.menuBarIcon"
        static let showMenuBarVolume = "SoundChannels.pref.showMenuBarVolume"
        static let startupMode = "SoundChannels.pref.startupMode"
        static let showOutputPicker = "SoundChannels.pref.showOutputPicker"
        static let lastSelectedMode = "SoundChannels.pref.lastSelectedMode"
    }

    @Published private(set) var language: AppLanguage
    @Published private(set) var appearance: AppearanceMode
    @Published private(set) var skin: AppSkin
    @Published private(set) var menuBarIcon: MenuBarIconStyle
    @Published private(set) var showMenuBarVolume: Bool
    @Published private(set) var startupMode: StartupMode
    @Published private(set) var showOutputPicker: Bool
    @Published private(set) var lastSelectedMode: ControlMode
    @Published private(set) var launchAtLogin: Bool = false
    @Published var launchAtLoginError: String?
    @Published var isPinned = false
    @Published var showingSettings = false

    private let defaults: UserDefaults
    private let applySystemEffects: Bool

    init(defaults: UserDefaults = .standard, applySystemEffects: Bool = true) {
        self.defaults = defaults
        self.applySystemEffects = applySystemEffects

        self.language = defaults.string(forKey: Keys.language).flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.appearance = defaults.string(forKey: Keys.appearance).flatMap(AppearanceMode.init(rawValue:)) ?? .system
        self.skin = defaults.string(forKey: Keys.skin).flatMap(AppSkin.init(rawValue:)) ?? .classicBlue
        self.menuBarIcon = defaults.string(forKey: Keys.menuBarIcon).flatMap(MenuBarIconStyle.init(rawValue:)) ?? .speaker
        self.showMenuBarVolume = defaults.object(forKey: Keys.showMenuBarVolume) as? Bool ?? false
        self.startupMode = defaults.string(forKey: Keys.startupMode).flatMap(StartupMode.init(rawValue:)) ?? .global
        self.showOutputPicker = defaults.object(forKey: Keys.showOutputPicker) as? Bool ?? true
        self.lastSelectedMode = defaults.string(forKey: Keys.lastSelectedMode).flatMap(ControlMode.init(rawValue:)) ?? .global

        if applySystemEffects {
            self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
            applyAppearance()
        }
    }

    var strings: AppStrings {
        AppStrings(language: language.resolved)
    }

    var initialControlMode: ControlMode {
        switch startupMode {
        case .global: .global
        case .standard: .channels
        case .rememberLast: lastSelectedMode
        }
    }

    func setLanguage(_ value: AppLanguage) {
        guard language != value else { return }
        language = value
        defaults.set(value.rawValue, forKey: Keys.language)
    }

    func setAppearance(_ value: AppearanceMode) {
        guard appearance != value else { return }
        appearance = value
        defaults.set(value.rawValue, forKey: Keys.appearance)
        applyAppearance()
    }

    func setSkin(_ value: AppSkin) {
        guard skin != value else { return }
        skin = value
        defaults.set(value.rawValue, forKey: Keys.skin)
    }

    func setMenuBarIcon(_ value: MenuBarIconStyle) {
        guard menuBarIcon != value else { return }
        menuBarIcon = value
        defaults.set(value.rawValue, forKey: Keys.menuBarIcon)
    }

    func setShowMenuBarVolume(_ value: Bool) {
        guard showMenuBarVolume != value else { return }
        showMenuBarVolume = value
        defaults.set(value, forKey: Keys.showMenuBarVolume)
    }

    func setStartupMode(_ value: StartupMode) {
        guard startupMode != value else { return }
        startupMode = value
        defaults.set(value.rawValue, forKey: Keys.startupMode)
    }

    func setShowOutputPicker(_ value: Bool) {
        guard showOutputPicker != value else { return }
        showOutputPicker = value
        defaults.set(value, forKey: Keys.showOutputPicker)
    }

    func recordUserSelectedMode(_ mode: ControlMode) {
        guard lastSelectedMode != mode else { return }
        lastSelectedMode = mode
        defaults.set(mode.rawValue, forKey: Keys.lastSelectedMode)
    }

    func applyAppearance() {
        guard applySystemEffects else { return }
        if let app = NSApp {
            app.appearance = appearance.nsAppearance
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        guard applySystemEffects else {
            launchAtLogin = enabled
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginError = strings.launchAtLoginFailed(error.localizedDescription)
        }
    }

    func refreshLaunchAtLoginStatus() {
        guard applySystemEffects else { return }
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func resetToDefaults() {
        language = .system
        appearance = .system
        skin = .classicBlue
        menuBarIcon = .speaker
        showMenuBarVolume = false
        startupMode = .global
        showOutputPicker = true
        lastSelectedMode = .global
        launchAtLoginError = nil
        isPinned = false

        defaults.removeObject(forKey: Keys.language)
        defaults.removeObject(forKey: Keys.appearance)
        defaults.removeObject(forKey: Keys.skin)
        defaults.removeObject(forKey: Keys.menuBarIcon)
        defaults.removeObject(forKey: Keys.showMenuBarVolume)
        defaults.removeObject(forKey: Keys.startupMode)
        defaults.removeObject(forKey: Keys.showOutputPicker)
        defaults.removeObject(forKey: Keys.lastSelectedMode)

        if applySystemEffects && launchAtLogin {
            try? SMAppService.mainApp.unregister()
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } else if !applySystemEffects {
            launchAtLogin = false
        }
        applyAppearance()
    }
}

struct AppStrings {
    let language: ResolvedLanguage
    private var isEnglish: Bool { language == .en }

    var appName: String { isEnglish ? "SoundChannels" : "声之轨" }

    func modeTitle(_ mode: ControlMode) -> String {
        switch mode {
        case .global: isEnglish ? "Global" : "全局"
        case .channels: isEnglish ? "Standard" : "标准"
        case .perApp: isEnglish ? "Advanced" : "高级"
        }
    }

    func channelTitle(_ channel: AudioChannel) -> String {
        switch channel {
        case .call: isEnglish ? "Call" : "通话"
        case .media: isEnglish ? "Media" : "媒体"
        }
    }

    func channelEmpty(_ channel: AudioChannel) -> String {
        switch channel {
        case .call: isEnglish ? "No active calls" : "当前无活跃通话"
        case .media: isEnglish ? "No media apps" : "暂无媒体应用"
        }
    }

    var controlModeLabel: String { isEnglish ? "Control Mode" : "控制模式" }
    var switchingModeLabel: String { isEnglish ? "Switching mode" : "正在切换音量模式" }
    var outputDevice: String { isEnglish ? "Output" : "输出设备" }
    var outputTo: String { isEnglish ? "Output to" : "输出到" }
    var followDefault: String { isEnglish ? "Follow Default" : "跟随默认设备" }
    var callProtection: String { isEnglish ? "Call Anti-Ducking" : "通话防压低" }
    var bluetoothNotice: String {
        isEnglish ? "Call anti-ducking is unavailable on Bluetooth outputs." : "蓝牙输出暂不支持通话防压低。"
    }
    var callDuckingNotice: String {
        isEnglish ? "Active calls may duck other apps' volume." : "语音通话可能压低其他应用的声音。"
    }
    var masterVolumeLabel: String { isEnglish ? "Master Volume" : "全局音量" }
    var deviceControlsVolume: String {
        isEnglish ? "Volume is controlled by this device." : "此设备的音量由设备本身控制。"
    }
    var emptyAppsPrompt: String {
        isEnglish ? "Apps will appear here once they play audio." : "播放音频后，应用会出现在这里。"
    }

    var statusSwitching: String { isEnglish ? "Switching…" : "正在切换…" }
    var statusUnavailable: String { isEnglish ? "Unavailable" : "控制不可用" }
    var statusPartiallyUnavailable: String { isEnglish ? "Partially Unavailable" : "部分控制不可用" }
    var statusAtSystemVolume: String { isEnglish ? "At System Volume" : "已达当前系统音量" }

    func summaryMore(_ names: String, total: Int) -> String {
        isEnglish ? "\(names) & \(total - 3) more" : "\(names) 等 \(total) 个应用"
    }

    var autoAssignHint: String {
        isEnglish ? "Auto-grouped by microphone usage" : "按麦克风自动区分通话与媒体"
    }
    func manualOverrideCount(_ count: Int) -> String {
        isEnglish ? "\(count) manual assignment\(count == 1 ? "" : "s")" : "已手动调整 \(count) 个应用归属"
    }
    var assignMenuTitle: String { isEnglish ? "Assign" : "调整归属" }
    func assignMenuItem(appName: String, current: AudioChannel, isManual: Bool) -> String {
        if isEnglish {
            let tag = isManual ? " (Manual)" : ""
            return "\(appName): \(channelTitle(current))\(tag) → \(channelTitle(current.opposite))"
        }
        let tag = isManual ? "（手动）" : ""
        return "\(appName)：\(channelTitle(current))\(tag) → 移至\(channelTitle(current.opposite))"
    }
    var resetAutoAssign: String { isEnglish ? "Restore Auto-Detection" : "恢复自动识别" }

    func muteLabel(muted: Bool, target: String? = nil) -> String {
        if let target {
            if isEnglish { return muted ? "Unmute \(target)" : "Mute \(target)" }
            return muted ? "取消\(target)静音" : "静音\(target)"
        }
        if isEnglish { return muted ? "Unmute" : "Mute" }
        return muted ? "取消静音" : "静音"
    }

    func volumeLabel(for target: String) -> String {
        isEnglish ? "\(target) Volume" : "\(target)音量"
    }

    var openPrivacy: String { isEnglish ? "Recording Permission" : "查看录制权限" }
    var dismiss: String { isEnglish ? "Dismiss" : "关闭提示" }

    var settingsButton: String { isEnglish ? "Settings" : "设置" }
    var refreshTooltip: String { isEnglish ? "Refresh Audio List (⌘R)" : "刷新音频列表 (⌘R)" }
    func pinTooltip(pinned: Bool) -> String {
        if isEnglish {
            return pinned ? "Unpin Panel" : "Pin Panel (stay open for screenshots)"
        }
        return pinned ? "取消固定面板" : "固定面板（截图时保持展开）"
    }
    var quitButton: String { isEnglish ? "Quit" : "退出" }

    // Bottom menu
    var showMenuBarVolume: String { isEnglish ? "Show Volume in Menu Bar" : "在菜单栏显示音量" }
    var refreshAudio: String { isEnglish ? "Refresh Audio List" : "刷新音频列表" }
    var settingsMenu: String { isEnglish ? "Settings…" : "设置…" }
    var quitApp: String { isEnglish ? "Quit SoundChannels" : "退出 声之轨" }

    // Settings view
    var back: String { isEnglish ? "Back" : "返回" }
    var settingsTitle: String { isEnglish ? "Settings" : "设置" }
    var resetDefaults: String { isEnglish ? "Reset" : "恢复默认" }

    var sectionAppearance: String { isEnglish ? "Appearance & Skin" : "外观与皮肤" }
    var appearanceLabel: String { isEnglish ? "Appearance" : "外观" }
    var languageLabel: String { isEnglish ? "Language" : "语言" }
    var skinLabel: String { isEnglish ? "Skin" : "皮肤" }

    var sectionMenuBar: String { isEnglish ? "Menu Bar" : "菜单栏" }
    var iconStyleLabel: String { isEnglish ? "Icon Style" : "图标样式" }

    var sectionGeneral: String { isEnglish ? "General & Panel" : "常规与面板" }
    var startupModeLabel: String { isEnglish ? "Startup Mode" : "启动时模式" }
    var showOutputPickerLabel: String { isEnglish ? "Show Per-Item Output" : "显示独立输出选择" }
    var launchAtLoginLabel: String { isEnglish ? "Launch at Login" : "开机自动启动" }
    var recordingPermissionButton: String {
        isEnglish ? "Audio Capture Permission…" : "音频录制权限…"
    }

    func languageTitle(_ value: AppLanguage) -> String {
        switch value {
        case .system: isEnglish ? "System" : "跟随系统"
        case .zhHans: "简体中文"
        case .en: "English"
        }
    }

    func appearanceTitle(_ value: AppearanceMode) -> String {
        switch value {
        case .system: isEnglish ? "System" : "跟随系统"
        case .light: isEnglish ? "Light" : "浅色"
        case .dark: isEnglish ? "Dark" : "深色"
        }
    }

    func skinTitle(_ value: AppSkin) -> String {
        switch value {
        case .classicBlue: isEnglish ? "Blue" : "经典蓝"
        case .auroraTeal: isEnglish ? "Teal" : "极光青"
        case .amberGold: isEnglish ? "Amber" : "琥珀橙"
        case .irisViolet: isEnglish ? "Violet" : "紫罗兰"
        case .coralRose: isEnglish ? "Coral" : "珊瑚粉"
        case .graphite: isEnglish ? "Graphite" : "石墨灰"
        }
    }

    func menuBarIconTitle(_ value: MenuBarIconStyle) -> String {
        switch value {
        case .speaker: isEnglish ? "Speaker" : "扬声器"
        case .waveform: isEnglish ? "Wave" : "声波"
        case .sliders: isEnglish ? "Sliders" : "调音台"
        }
    }

    func startupModeTitle(_ value: StartupMode) -> String {
        switch value {
        case .global: isEnglish ? "Global" : "全局"
        case .standard: isEnglish ? "Standard" : "标准"
        case .rememberLast: isEnglish ? "Last Used" : "记住上次"
        }
    }

    func launchAtLoginFailed(_ detail: String) -> String {
        isEnglish
            ? "Could not update launch at login: \(detail)"
            : "无法更新开机自启设置：\(detail)"
    }
}
