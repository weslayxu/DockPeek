# DockPeek

一个追求极致轻量与低开销的 macOS **Dock 实时动态窗口预览** 工具，风格贴近 Windows 10/11 任务栏预览，并原生适配 **macOS 26/27 Liquid Glass** 设计规范。

## 特点

- **纯 AppKit + CoreAnimation（零 SwiftUI、零第三方依赖）**
  - Release `.app` 包体积仅 **~330 KB**
  - 空闲 CPU **0.0%**，常驻内存约 **50 MB**
- **零拷贝实时动态预览**
  - 悬停期间按卡片目标像素尺寸启动低帧率 **`SCStream`**（默认 `15 fps`，可在设置中切换 `10 / 15 / 20 / 30 fps`）
  - 直接将 `CVPixelBufferGetIOSurface()` 交给 `CALayer.contents` 由 WindowServer 硬件合成，**无 `CGImage` 转换、无 CPU 缩放、无像素回读**
  - 移开鼠标立即停流并释放纹理，**零后台常驻流**
- **秒开首帧占位（可选）**
  - 支持使用 `CGSHWCaptureWindowList` 同步垫一张低分辨率占位帧，再无缝衔接 `SCStream` 动态画面
- **零轮询 Dock 监听**
  - 使用 `AXObserver` 订阅 Dock 的 `kAXSelectedChildrenChangedNotification`；鼠标移动监听仅在预览浮窗可见期间挂载
- **macOS 27 原生 Liquid Glass**
  - 显式链接 macOS 27.3 SDK（`minos 26.0`），原生启用 `NSGlassEffectView`（含 `effectIsInteractive` 动态交互光影）与原生 `NSSwitch` / `NSSlider` / `NSPopUpButton` 控件
  - 严格对齐标题栏（顶部齐平 + 悬停长标题跑马灯滚动）
  - 支持 **固定统一尺寸（Windows 风格）** 与 **按窗口比例动态** 切换、连续尺寸滑动条、浅/深/自动外观、标准/清透玻璃
  - 支持 **鼠标左键激活窗口**、**中键关闭窗口**、悬停显现原生风格 **红/黄灯按钮**（关闭 / 最小化恢复）
  - 兼容 `layer 1...3` 的主窗口（例如部分 Electron 置顶窗口）

## 系统要求

- **macOS 26.0+**（推荐 **macOS 27+** 以获得完整交互式 Liquid Glass 效果）
- **Swift 5.10+** / Xcode Command Line Tools

## 构建与运行

```bash
./build-app.sh
open TaskbarPreview.app
```

### 避免每次重编译都重新授权系统权限

macOS TCC 会根据代码签名的 Designated Requirement 判断是否是同一个应用。默认的 ad-hoc 签名（`-`）在每次重新编译后哈希都会变化，导致需要重新勾选权限。

你可以传入自己本机钥匙串里的开发证书（先用 `security find-identity -v -p codesigning` 查看 SHA-1）：

```bash
SIGN_IDENTITY="<你的证书SHA-1或名称>" ./build-app.sh
```

只需要授权一次，之后重新编译都不会再丢失权限。

## 所需系统权限

首次运行时点击菜单栏图标 → **设置…** 按指引授权：

1. **辅助功能（Accessibility）**：用于监听 Dock 图标悬停事件及激活/关闭窗口。
2. **屏幕录制（Screen Recording）**：用于获取窗口实时动态缩略图。

## 项目结构

```text
Sources/TaskbarPreview/
├── AppDelegate.swift              # 入口、菜单栏图标与生命周期协调
├── AppSettings.swift              # UserDefaults 设置模型
├── DockWatcher.swift              # AXObserver Dock 监听与联合安全区防抖
├── LiveCaptureSession.swift       # SCStream -> IOSurface -> CALayer 零拷贝捕获
├── PreviewPanel.swift             # NSPanel + NSGlassEffectView 预览浮窗与红黄灯卡片
├── PrivateAPIs.swift              # CoreDock / SkyLight 最小私有符号声明
├── SettingsWindowController.swift # 原生 AppKit macOS 27 设置窗口
└── WindowFinder.swift             # 窗口枚举、过滤、激活与最小化/关闭
```

## 致谢与说明

- 本项目在架构调研阶段参考了 [DockDoor](https://github.com/ejbills/DockDoor) 关于 macOS Dock `AXObserver` 与 `SkyLight` 窗口过滤的经验，核心代码全部从零以极简纯 AppKit + `IOSurface` 零拷贝重写。
- 涉及少量 macOS 私有符号（`CoreDockGetOrientationAndPinning`、`_AXUIElementGetWindow`、`CGSHWCaptureWindowList`、`CGSCopySpacesForWindows`），仅适用于个人学习与非 App Store 分发。

## License

[MIT](LICENSE)
