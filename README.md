# DockPeek

一个追求极致轻量与低开销的 macOS **Dock 实时动态窗口预览** 工具，风格贴近 Windows 10/11 任务栏预览，并原生适配 **macOS 26/27 Liquid Glass** 设计规范。

## 特点

- **纯 AppKit + CoreAnimation（零 SwiftUI、零第三方依赖）**
  - 只为可见卡片和左右各一张相邻卡片准备预览，最多同时启动 4 个录屏流
- **零拷贝实时动态预览**
  - 悬停期间按卡片目标像素尺寸启动低帧率 **`SCStream`**（默认 `15 fps`，可在设置中切换 `10 / 15 / 20 / 30 fps`）
  - 直接将 `CVPixelBufferGetIOSurface()` 交给 `CALayer.contents` 由 WindowServer 硬件合成，后台只比较缩略图的 BGRA 像素，跳过重复帧，不生成新的图像副本。
  - 静止窗口按 6 fps 采样，连续变化后提升帧率。指针下的卡片优先使用设定上限，其他卡片按当前录屏数分配帧率。浮窗隐藏后停流并释放纹理，**零后台常驻流**
- **秒开首帧占位（可选）**
  - 支持使用 `CGSHWCaptureWindowList` 在后台获取占位帧，再无缝衔接 `SCStream` 动态画面
- **事件驱动的 Dock 监听**
  - 使用 `AXObserver` 订阅 Dock 的 `kAXSelectedChildrenChangedNotification`；鼠标移动监听仅在预览浮窗可见期间挂载
  - 浮窗显示时每 80 ms 复查指针位置，防止漏掉移出事件。每秒在后台核对窗口列表，关闭操作后提前核对。长按 350 ms 后将按下事件交还 Dock。
- **macOS 27 原生 Liquid Glass**
  - 显式链接 macOS 27.3 SDK（`minos 26.0`），原生启用 `NSGlassEffectView`（含 `effectIsInteractive` 动态交互光影）与原生 `NSSwitch` / `NSSlider` / `NSPopUpButton` 控件
  - 严格对齐标题栏（顶部齐平 + 悬停长标题跑马灯滚动）
  - 支持 **固定统一尺寸（Windows 风格）** 与 **按窗口比例动态** 切换、连续尺寸滑动条、浅/深/自动外观、标准/清透玻璃
  - 支持 **鼠标左键激活窗口**、**中键关闭窗口**、悬停显现原生风格 **红灯关闭按钮**
  - 兼容 `layer 1...3` 的主窗口（例如部分 Electron 置顶窗口）

## 设置

使用原生 AppKit 工具栏切换通用、外观及权限面板。设置自动保存，重新打开时恢复上次使用的面板。

## 系统要求

- **macOS 26.0+**（推荐 **macOS 27+** 以获得完整交互式 Liquid Glass 效果）
- 使用包含 macOS 27 SDK 和 Swift Testing 的 Xcode，测试命令为 `swift test`

## 构建与运行

```bash
./build-app.sh
open TaskbarPreview.app
```

### 开发签名

构建脚本自动选取钥匙串中唯一有效的 Apple Development 身份。存在多个身份时，用 `SIGN_IDENTITY` 指定证书。脚本拒绝临时签名，先验证新包，再将旧版备份到 `.build/sign.*/previous.app`。

```bash
security find-identity -v -p codesigning
SIGN_IDENTITY="<证书 SHA-1>" ./build-app.sh
```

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
├── PreviewPanel.swift             # NSPanel + NSGlassEffectView 预览浮窗与窗口卡片
├── PreviewPolicy.swift            # 可见范围与录屏启动队列
├── PrivateAPIs.swift              # CoreDock / SkyLight 最小私有符号声明
├── SettingsWindowController.swift # 原生 AppKit macOS 27 设置窗口
└── WindowFinder.swift             # 窗口枚举、过滤、激活与最小化/关闭
```

## 致谢与说明

- 本项目在架构调研阶段参考了 [DockDoor](https://github.com/ejbills/DockDoor) 关于 macOS Dock `AXObserver` 与 `SkyLight` 窗口过滤的经验，核心代码全部从零以极简纯 AppKit + `IOSurface` 零拷贝重写。
- 涉及少量 macOS 私有符号（`CoreDockGetOrientationAndPinning`、`_AXUIElementGetWindow`、`CGSHWCaptureWindowList`、`CGSCopySpacesForWindows`），仅适用于个人学习与非 App Store 分发。

## License

[MIT](LICENSE)
