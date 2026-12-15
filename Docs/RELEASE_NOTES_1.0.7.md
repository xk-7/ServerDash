# ServerDash 1.0.7（Build 12）

这一版更新了 Mac 版 RDP 远程桌面使用的 FreeRDP 和 OpenSSL，纳入上游已发布的安全修复。其他功能与 1.0.6 相同。

> **建议更新**　v1.0.6 的 Mac 安装包内嵌 FreeRDP 3.31.0 和 OpenSSL 3.5.8，均在上游部分安全公告列出的受影响范围内。仍在旧版本中使用 RDP 的用户请更新到 1.0.7，尤其不要用旧版本连接不受信任的服务器。

## 主要变化

- **RDP 依赖升级**　FreeRDP/WinPR 由 3.31.0 升级至 [3.34.2](https://github.com/FreeRDP/FreeRDP/releases/tag/3.34.2)，OpenSSL 由 3.5.8 升级至 [3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10)（3.5 长期支持版本）。新版本包含 FreeRDP 公告中[高危客户端内存越界写入](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-2hm9-2h5q-x525)（3.33.0 修复）和[服务器可触发的客户端崩溃](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-v57c-65hw-v6vr)（3.34.0 修复）的修复，以及 [OpenSSL 3.5 安全公告](https://openssl-library.org/news/vulnerabilities-3.5/)所列 OpenSSL 3.5.9 和 3.5.10 的安全修复。
- **连接安全设置保持不变**　仍要求 NLA 和 TLS 1.2 及以上版本，证书确认方式不变。上游新增的 VideoToolbox H.264 解码、剪贴板文件传输和 UDP 传输选项保持关闭，启用的 RDP 构建选项和通道与 1.0.6 相同。
- **其他功能**　SSH、SFTP、监控和 iPhone、iPad 功能与 1.0.6 相同。两个模拟器包不包含 RDP 依赖，仅更新版本号。

这些上游问题对 ServerDash 的实际影响尚未确认。本次更新只针对上述依赖版本，不代表 ServerDash 已消除全部安全风险。RDP 仍在开发中，尚未在真实 Windows 主机上测试。

## 下载与安装

**[下载 macOS 通用安装包（DMG）](https://github.com/xk-7/ServerDash/releases/download/v1.0.7/ServerDash-1.0.7-macOS.dmg)** · [SHA-256 校验清单](https://github.com/xk-7/ServerDash/releases/download/v1.0.7/ServerDash-1.0.7-SHA256SUMS.txt) · [离线发布说明](https://github.com/xk-7/ServerDash/releases/download/v1.0.7/ServerDash-1.0.7-Release-Notice.md)

支持 macOS 14 及以上版本的 Apple Silicon 和 Intel Mac。核对校验值后，打开 DMG，将 `ServerDash.app` 拖入“应用程序”，替换旧版本即可。应用采用本地临时签名（ad-hoc），未经 Apple 公证。首次打开时，Gatekeeper 可能提示无法验证开发者。确认安装包来自本发布页且校验通过后，可在“系统设置 › 隐私与安全性”中选择仍要打开。

**iPhone 和 iPad 的 ZIP 仅供 Xcode 模拟器使用，不能安装到实体设备。** 在 Mac 上请选择 iOS 或 iPadOS 18 及以上版本的模拟器。

[下载 iPhone 模拟器版](https://github.com/xk-7/ServerDash/releases/download/v1.0.7/ServerDash-1.0.7-iPhone-Simulator.zip) · [下载 iPad 模拟器版](https://github.com/xk-7/ServerDash/releases/download/v1.0.7/ServerDash-1.0.7-iPad-Simulator.zip) · [模拟器安装说明](https://github.com/xk-7/ServerDash/blob/v1.0.7/Docs/SIMULATOR_INSTALL.md)

## 核对下载文件

将下载的安装包和校验清单保存在同一目录，保留原文件名。在终端中进入该目录，运行以下命令。

```bash
shasum -a 256 -c --ignore-missing ServerDash-1.0.7-SHA256SUMS.txt
```

请确认下载的每个文件都出现在输出中并显示 `OK`。清单覆盖 DMG、两个模拟器 ZIP 和离线发布说明。若文件未列出或校验失败，请先检查文件名，再从本发布页重新下载。

## 验证范围

FreeRDP 和 OpenSSL 源码包的 SHA-256 与官方发布附件及上游校验文件一致。两者从官方源码为 Apple Silicon 和 Intel 分别构建，每个架构均已确认只包含新版本。本次检查包括 RDP 桥接的内存安全检查，以及 Mac 通用版和移动端的编译。未在真实 Windows 主机、Intel 实体 Mac 或实体 iPhone、iPad 上验收。
