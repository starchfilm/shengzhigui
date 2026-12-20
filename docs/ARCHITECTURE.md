# 架构说明

## 目录

```text
Sources/
  SoundChannels/
    SoundChannelsApp.swift  原生 NSStatusItem + StatusPanel 下拉面板、三栏滑块与内嵌设置界面
    AppPreferences.swift    外观、皮肤、语言、菜单栏显示、启动模式、固定状态与开机自启
    VolumeSlider.swift      保持轨道颜色（随皮肤与静音态变化）的原生音量滑条
    AudioModel.swift        界面状态、设置、设备刷新与操作协调
    AudioController.swift   在串行后台队列上管理音频通道
    AudioRoute.swift        单个应用的采集、处理和播放生命周期
    Hardware.swift          Core Audio 设备、进程与系统音量接口
  AudioBridge/
    AudioBridge.c          实时缓冲、音量渐变和带限重采样
    include/AudioBridge.h  Swift 与 C 的接口
Tests/AudioBridgeTests/     音频处理单元测试
Resources/Info.plist        应用标识、显示名称和授权文案
Scripts/build-app.sh        构建、打包和本机临时签名
```

## 音频路径

```text
应用进程 → Core Audio Process Tap → 只包含 Tap 的私有聚合设备
        → C 环形缓冲与音量处理 → AVAudioEngine → 指定输出设备
```

Tap 使用 `mutedWhenTapped`：读取期间替代应用原输出，停止读取后恢复原路径。聚合设备不包含硬件麦克风，避免主动打开耳机麦克风。

控制模式分为三种：`全局`（`.global`）、`标准`（`.channels`）和 `高级`（`.perApp`）。后两者共用同一套 `AudioController` / `AudioRoute` 管道，从当时的系统音量初始化各通道或应用滑条。`标准` 按 `isCallActive`（使用麦克风且有活跃音频输出）将应用自动归入 `.call` 或 `.media`，并支持在 `channelOverrides` 中手动覆盖或一键恢复自动识别；切换 `.channels` → `.perApp` 时会将各应用当前生效的通道设置写入 `settings`，避免切换瞬间音量跳变。保持初始音量并跟随默认设备的应用走原生路径；`isNative` 中的 `duringCall` 始终绑定真实的 `app.isCallActive`，而非手动通道归属。需要提高内置输出的设备音量时，先建立正在播放的音频通道，并根据 Core Audio 的设备音量曲线计算各通道的相对增益。切回 `全局` 时先归还设备音量，再释放 Tap。检测到通话应用正在使用麦克风时，设备音量保留原有上限。手动从系统调整设备音量后，以用户的调整为准。

开启“通话防压低”（默认关闭、`UserDefaults` 持久化）且当前默认输出为非蓝牙设备、存在活跃通话应用时，其余跟随默认设备的媒体应用会强制进入转播通道，并在 `AudioController` 中对转播进程所在设备调用按客户端生效的 `AudioDeviceDuck(..., 0.999, ...)`；调节处于通话中的应用音量时，优先通过设备流级 Process Tap（`CATapDescription(processes:deviceUID:stream:)`）接管其输出。停止最后一条受保护路由、切换默认输出、关闭独立控制或退出应用时，释放该请求并无条件清理所有 Tap、聚合设备、引擎与 C 缓冲（设备已拔出时忽略失效对象句柄错误）。

切换输出时保留 Tap、聚合设备、环形缓冲和源音频格式，仅停止旧 `AVAudioEngine`、调用 `SCBridgeSetOutputRate` 按新设备采样率重新生成插值核，再重建播放引擎并设置新设备。切换失败时尝试恢复先前设备；应用进程集合或设备流目标变化时重建整个通道。

C 音频桥使用 64 抽头、1024 相位的 Blackman 窗 sinc 插值；在建立通道时预计算系数，实时回调不分配内存。相邻相位系数插值以降低相位量化误差；降采样时收窄截止频率。同采样率且无分数相位时走直接复制路径，保留相同的固定滤波延迟。读指针保留插值需要的历史样本，避免生产者提前覆盖。缓冲补偿阈值按实际回调长度缩放，不再把正常的 480 帧回调误判为饥饿。

## 线程与状态

- 主线程维护 SwiftUI 状态，不直接创建、切换或销毁音频通道。
- `AudioController` 的串行队列负责通道生命周期，向界面传递值类型快照。
- 独立硬件队列枚举应用和设备，处理全局模式的音量与默认输出。独立模式的设备音量与转播增益在音频控制队列上协调。
- 实时回调使用 C11 原子变量和单生产者、单消费者环形缓冲，不加锁、不分配内存。
- 应用音量调整合并后提交。设备、应用和通道状态每秒同步，界面不依据瞬时音频峰值切换文字。
- 模式切换期间暂停通道更新。恢复全局完成后清空当前独立控制的音量、静音、输出选择及通道手动归属。

## 命名和配置

产品显示名称为“声之轨”。为保留本机授权和已有设置，内部 Swift 包、可执行文件和标识仍使用 `SoundChannels`、`com.starchfilm.SoundChannels`。修改这些标识时需要考虑权限和偏好设置迁移。

程序不持久化音频，不包含网络请求。构建缓存、应用产物和本机临时维护脚本均不进入 Git。

## 测试边界

### 恢复系统播放

关闭独立控制时停止并释放采集回调、聚合设备和 process tap，检查各操作返回值；恢复全部应用时，界面等待完成后再关闭开关，失败时保留重试入口。

旧版 `DuckingProtection` 写入未公开的 `duck` 属性，会留下压低其他客户端声音的状态，导致转播停止后原应用无声。现已移除该属性写入、定时器和保护功能声明。仅检查资源释放或播放进程仍活跃不足以确认恢复，必须检查物理设备输出流的非零信号。

界面层采用原生 AppKit `NSStatusItem` + 非激活式 `StatusPanel`（`NSPanel`，`hidesOnDeactivate = false`）承载 SwiftUI `MixerPanelView`，配合 `FlippedVisualEffectView`（顶部原点对齐）与 `onGeometryChange` 驱动的零时长原子 `setFrame` 更新高度。仅在点击面板外部、按 `Esc` 或再次点击菜单栏图标时收起，避免切焦点导致第三方截图工具无法捕获；底部提供临时「固定面板」按钮（关闭或退出时复位）。`NSStatusItem.button` 使用 `imagePosition = .imageLeading` 同时稳定显示图标与实时音量百分比。顶部与设置页统一采用自绘等宽 `SegmentedTabBar`（`matchedGeometryEffect` 滑动高亮胶囊），卡片容器禁用隐式动画以消除切换闪烁。

开关的轨道和滑块位置由显式 SwiftUI 样式绘制，不显示重复的开关文字，避免非活动窗口的系统开关灰化导致误读；保留原生 Toggle 的辅助功能语义。音量滑条使用 `NSSlider` 保留拖动、键盘和辅助功能，通过自定义 `NSSliderCell` 绘制随皮肤变色、静音时自动灰化的进度轨道。

自动测试共 24 项（含 2 项需本机硬件与采集权限的集成测试），覆盖 C 音频桥数学与缓冲行为、双通道分类与手动覆盖、通话保护筛选、模式切换、偏好设置持久化、菜单栏音量状态及四态面板 `NSHostingView` 高度测量，但仍不能代替系统权限、硬件路由和真实听感验证。调整通道生命周期或设备切换逻辑后，应在打包后的应用中播放音频，检查切换、恢复、设备断开与退出行为。

切换日志使用 subsystem `com.starchfilm.SoundChannels`、category `Audio`，记录复用采集通道时的播放引擎切换耗时。内部耗时不等于用户听到的断音长度。
