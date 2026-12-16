# ServerDash iPhone / iPad Simulator 安装说明

此附件仅适用于安装了 Xcode 26 的 macOS，不能安装到实体 iPhone 或 iPad。

1. 在 Xcode 中启动一个 iOS 18 或更高版本的 iPhone / iPad Simulator。
2. 解压下载的 ZIP 文件。
3. 将 `ServerDashMobile.app` 拖入已启动的 Simulator，或在解压目录执行：

```bash
xcrun simctl install booted ServerDashMobile.app
xcrun simctl launch booted com.serverdash.app.ios
```

iPhone 与 iPad 使用同一个通用移动端 Target，但发布时分别构建和验证；iPad 包限定为左右横屏，并使用双栏导航。

从 1.0.9 候选版起，两个 ZIP 都为 `安装说明.md` 标记 UTF-8 编码。制作发布包时，脚本会检查 iPhone 17 Pro 和 iPad Air 11-inch (M3) 对应的可用 Xcode 目的地。安装已下载的应用时可使用兼容的同类模拟器。
