# ServerDash iPhone / iPad Simulator 安装说明

**1.0.10（Build 15）尚未发布。** 本说明适用于该版本的本地测试包和已发布的 1.0.9（Build 14）。两个 ZIP 仅供 Mac 上的 Xcode 模拟器使用，不能安装到实体 iPhone 或 iPad。

1. 在 Mac 上用 Xcode 26 启动一个运行 iOS 或 iPadOS 18 及以上版本的 iPhone 或 iPad 模拟器。
2. 用同一版本随附的 SHA-256 清单核对文件，解压对应的 ZIP，打开包含 `ServerDashMobile.app` 和 `安装说明.md` 的文件夹。
3. 将 `ServerDashMobile.app` 拖入已启动的模拟器。也可以在终端中进入上述文件夹，确保只启动了目标模拟器，然后运行以下命令。

```bash
xcrun simctl install booted ServerDashMobile.app
xcrun simctl launch booted com.serverdash.app.ios
```

iPhone 与 iPad 使用同一个 `ServerDashMobile` 目标，发布时分别构建和验证。iPad 仅支持左右横屏，窗口宽度充足时显示双栏导航。

1.0.9 为两个 ZIP 中的中文文件名 `安装说明.md` 标记了 UTF-8 编码。发布脚本会在编译前检查 iPhone 17 Pro 和 iPad Air 11-inch (M3) 两种模拟器。安装已下载的应用时可选择其他兼容的同类模拟器。
