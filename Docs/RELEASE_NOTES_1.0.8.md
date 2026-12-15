# ServerDash 1.0.8（Build 13）

这一版改善了 Mac 上部分面板在小窗口中的布局，也让辅助技术更容易识别终端工作区和预览区域。iPhone 和 iPad 的应用功能与 1.0.7 相同。

## 主要变化

- **小窗口布局**　“连接路线与代理”“SSH 隧道管理”“批量执行命令”和“导出 GIF 片段”四个面板改用统一的默认高度，为标题和操作按钮留出更多空间。
- **终端辅助功能**　“终端工作区”“终端外观”和“终端预览”现在都有独立的分组和名称。在较窄的设置页面里，辅助技术也能分辨展开按钮、浅色与深色切换控件和预览内容。

## 打包与测试

- 制作 macOS DMG 和两个模拟器 ZIP 时，打包脚本会统一设置副本中文件和目录的权限，减少打包环境差异带来的影响。新增的离线测试覆盖了不同的默认权限、符号链接和权限设置失败的情况。
- 在合并[本次 Mac 界面改动（#13）](https://github.com/xk-7/ServerDash/pull/13)之前，两次独立运行均通过了全部 25 项界面自动化测试。

## 下载与安装

**[下载 macOS 通用安装包（DMG）](https://github.com/xk-7/ServerDash/releases/download/v1.0.8/ServerDash-1.0.8-macOS.dmg)** · [SHA-256 校验清单](https://github.com/xk-7/ServerDash/releases/download/v1.0.8/ServerDash-1.0.8-SHA256SUMS.txt) · [离线发布说明](https://github.com/xk-7/ServerDash/releases/download/v1.0.8/ServerDash-1.0.8-Release-Notice.md)

支持 macOS 14 及以上版本的 Apple Silicon 和 Intel Mac。核对校验值后，打开 DMG，将 `ServerDash.app` 拖入“应用程序”，替换旧版本即可。应用采用本地临时签名（ad-hoc），未经 Apple 公证。首次打开时，Gatekeeper 可能提示无法验证开发者。确认安装包来自本发布页且校验通过后，可在“系统设置 › 隐私与安全性”中选择仍要打开。

**iPhone 和 iPad 的 ZIP 仅供 Xcode 模拟器使用，不能安装到实体设备。** 在 Mac 上请选择 iOS 或 iPadOS 18 及以上版本的模拟器。

[下载 iPhone 模拟器版](https://github.com/xk-7/ServerDash/releases/download/v1.0.8/ServerDash-1.0.8-iPhone-Simulator.zip) · [下载 iPad 模拟器版](https://github.com/xk-7/ServerDash/releases/download/v1.0.8/ServerDash-1.0.8-iPad-Simulator.zip) · [模拟器安装说明](https://github.com/xk-7/ServerDash/blob/v1.0.8/Docs/SIMULATOR_INSTALL.md)

## 核对下载文件

将下载的安装包和校验清单保存在同一目录，保留原文件名。在终端中进入该目录，运行以下命令。

```bash
shasum -a 256 -c --ignore-missing ServerDash-1.0.8-SHA256SUMS.txt
```

清单覆盖 DMG、两个模拟器 ZIP 和离线发布说明。请确认其中已下载的文件都出现在输出中并显示 `OK`。若文件未列出或校验失败，请先检查文件名，再从本发布页重新下载。

## 验证范围

Mac 界面自动化测试使用离线样例，打包权限测试使用模拟应用。测试范围不包括真实服务器、Intel 实体 Mac、实体 iPhone 或 iPad，也未做完整的 VoiceOver 验收。

Mac 版 RDP 仍在开发中，尚未在真实 Windows 主机上验证。它沿用 1.0.7 的 FreeRDP/WinPR 3.34.2 和 OpenSSL 3.5.10，仍要求 NLA 和 TLS 1.2 及以上版本，证书确认方式不变。
