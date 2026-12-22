# ServerDash

[English](README.md) | **简体中文**

ServerDash 是一款面向 Linux VPS 的原生 macOS、iPhone 与 iPad 监控、SSH 终端和 SFTP 客户端。应用基于 SwiftUI 构建，最低支持 macOS 14 或 iOS/iPadOS 18，不需要在服务器安装 Agent。

**1.0.10（Build 15）正在开发，尚未发布。** 移动端监控与 Mac 逐台重试结果详见[候选版说明](Docs/RELEASE_NOTES_1.0.10.md)。以下下载均为 1.0.9。

## 下载 [ServerDash 1.0.9](https://github.com/xk-7/ServerDash/releases/tag/v1.0.9)（Build 14）

**[macOS 通用安装包（DMG）](https://github.com/xk-7/ServerDash/releases/download/v1.0.9/ServerDash-1.0.9-macOS.dmg)** · [SHA-256 校验清单](https://github.com/xk-7/ServerDash/releases/download/v1.0.9/ServerDash-1.0.9-SHA256SUMS.txt) · [离线发布说明](https://github.com/xk-7/ServerDash/releases/download/v1.0.9/ServerDash-1.0.9-Release-Notice.md)

支持 macOS 14 及以上版本的 Apple Silicon 和 Intel Mac。应用采用本地临时签名（ad-hoc），未经 Apple 公证。

[iPhone ZIP](https://github.com/xk-7/ServerDash/releases/download/v1.0.9/ServerDash-1.0.9-iPhone-Simulator.zip) 和 [iPad ZIP](https://github.com/xk-7/ServerDash/releases/download/v1.0.9/ServerDash-1.0.9-iPad-Simulator.zip) **仅供 Xcode 模拟器使用**，需要 iOS 或 iPadOS 18 及以上版本，不能安装到实体设备。详见[模拟器安装说明](Docs/SIMULATOR_INSTALL.md)。

将下载的文件和校验清单放在同一目录，保留原文件名。在该目录下运行以下命令，确认下载的 DMG、ZIP 或离线发布说明都出现在输出中并显示 `OK`。

```bash
shasum -a 256 -c --ignore-missing ServerDash-1.0.9-SHA256SUMS.txt
```

[GitHub 最新正式版本](https://github.com/xk-7/ServerDash/releases/latest) · [全部发布](https://github.com/xk-7/ServerDash/releases)

## 核心能力

### AI 助手（macOS）

- 点击 **会话 → ✨ → AI** 打开右侧运维助手；原有“状态／代码片段”仍保留。通过 **AI 菜单 → 打开通用对话** 或面板中的“通用对话”打开独立窗口，不自动读取终端。
- **设置 → AI 助手** 支持 OpenAI、Anthropic/Claude、Gemini、DeepSeek、通义千问、火山引擎/方舟、Ollama 和自定义 OpenAI 兼容 API。每家独立保存地址、Keychain 凭据、模型与参数；暂不提供内置登录通道。
- 模型可搜索、主动刷新或手动填写 ID／推理接入点 ID；支持模型允许的 Temperature、正整数 Max Tokens（新配置默认 4096），以及 1–50 条历史消息（默认 20，不含当前问题）。模型可用性由服务与账号权限决定。
- AI 面板切换提供商会新建对话，不转发旧历史；修改 API 地址后不沿用旧 Key，继续使用需新建对话。状态仍为默认检查器页面，Claude、Gemini、Ollama 分别使用原生流式协议。
- 每个 SSH 连接单独授权终端上下文，仅点击发送时采集。选中终端内容后右键“发送给 AI／AI 解释”会准备草稿与附件，确认后才发送。附件有大小上限且不随聊天保存，但可见输出、用户消息和 AI 回复仍可能含有秘密。
- 最多保存 50 个本地对话，支持名称搜索、消息复制／删除与清空；请求上下文默认最近 20 条，可调整。不会自动淘汰旧对话，不同步、不持续上传终端内容。
- 单行 Shell 建议可以“填入命令栏”，或在确认命令与目标后执行；只允许向原面板的原连接发送。多行脚本仅提供复制，不自动运行。API Key 独立保存在“仅本设备”的 Keychain 项中。
- 首版仅 macOS；iPhone／iPad 和原有离线命令补全保持不变。详见 [使用、安全与兼容性说明](Docs/AI_ASSISTANT.md) 和 [验收记录](Docs/AI_ASSISTANT_QA.md)。

### 会话录制（macOS）

- 在已连接 SSH 面板的现有工具栏点击“录制／停止”，每个面板独立保存；切换标签和页面继续录制。
- 侧栏“录制”支持本地回放、0.25×–8× 倍速、跳过空闲和时间轴跳转；支持最多五分钟 GIF 片段、1–30 FPS、画质缩放及文字水印。
- 默认保存到 `~/Documents/ServerDash/recordings`，可在“设置 → 录制”调整目录和文件名模板。
- 不录制原始键盘事件或隐藏密码输入，但当前屏幕和输出仍可能包含秘密；没有可靠自动脱敏或防篡改审计保证。iPhone/iPad 暂不开放录制。
- 详见[录制使用与安全说明](Docs/SESSION_RECORDING.md)及[验收记录](Docs/SESSION_RECORDING_QA.md)。

### 多标签与终端分屏

- 三端共用 SSH 工作区，标签不设固定数量上限（仍受内存和服务器限制）。**+** 可创建 SSH、SFTP 和监控标签；macOS 另提供内嵌 RDP、本地 Shell、串口标签，并通过系统“屏幕共享”启动 VNC。
- 拖拽排序，右键或长按关闭当前/其他/全部标签；标签保持固定宽度，支持横向滚动和前后切换按钮。
- **Ctrl+Tab / Ctrl+Shift+Tab** 切换标签；**Ctrl+Shift+D** 向右分屏，**Ctrl+Shift+E** 向下分屏，**Ctrl+Shift+W** 关闭活跃面板。移动端快捷键需要硬件键盘。
- 每标签最多 16 个独立 SSH 面板。通过 **+ → 服务器 → 分屏** 连接不同主机，拖动分隔线调整比例，可整理为最多 **4×4 网格**，或放大单面板而不关闭其他连接。
- **Ctrl+F** 搜索滚屏内容（Mac 也支持 **⌘F**），可见行中的匹配高亮。内置 URL、IPv4、IPv6、邮箱、日期时间、文件路径、数字 7 类高亮，支持自定义正则和 12 种颜色，不修改输出与复制内容。
- 命令栏提供历史、Linux 命令库与片段补全，发送前需确认；历史支持搜索、重新填入、关闭记录与清空。
- 直接终端输入的自动历史/补全需要 OSC 133 Shell 集成。点击 **… → 启用自动命令历史**，选择 Bash 4.4+ 或 Zsh，在提示符下确认发送；只调整当前 Shell，不写远程配置文件。已有集成无需重复设置，其他 Shell 使用命令栏。
- 历史仅存本机，最多 2,000 条，不采集原始按键和密码回答。前导空格、控制字符、赋值或已识别敏感关键词的命令不保存；过滤无法识别所有秘密，涉及其他私密参数请关闭记录。历史不参与同步与导出。
- **会话 → 选择机器** 直接进入统一终端工作区；普通机器列表仍进入监控详情。普通选择复用该主机最近使用的 SSH 面板（含断开的面板），只有“新建标签”或“分屏”建立独立连接；取消选机不改变页面与会话。
- 布局仅存内存。前台切页保留 SSH、SFTP 与传输，由工作区控制器持有任务；关闭含传输的标签需确认，批量关闭只确认一次。移动端非当前页完成的下载保留“保存到文件”入口。
- 移动端进入系统后台仍会中断连接；重连读取最新配置并重新检查凭据和主机信任，建立新 Shell，不承诺恢复远程进程或文件断点续传。最终验证状态见 [会话导航验收记录](Docs/SESSION_NAVIGATION_QA.md)。

设计边界及人工验收项见 [终端工作区说明](Docs/TERMINAL_WORKSPACE.md)。

### Linux 资源监控

- CPU 总体/每核心、温度、Load、内存、Swap、进程和登录用户。
- 网络接口实时速率、累计流量及 vnStat 小时/日/周/月/年历史。
- 文件系统容量、块设备吞吐、IOPS 和读写延迟。
- NVIDIA GPU 利用率、显存、温度、风扇、功耗和 GPU 进程。
- Docker 版本、容器状态、镜像与运行详情。
- 可排序、可隐藏的监控卡片；不可用能力自动隐藏。
- 三端仪表盘和机器页共用搜索、分组、标签与监控开关筛选，支持名称、分组和添加时间排序。空格分隔的关键词可跨名称、地址、用户名、标签与备注组合匹配；筛选不改变监控范围。Mac 工具栏支持仅重试失败监控（`⌘⇧R`）。
- Mac 仪表盘的**需要处理**筛选统计当前分组、子组、标签与搜索结果中已启用监控且采集失败或数据过期的 SSH 主机。可单台重试，也可在筛选范围内批量重试。范围重试与两个全局快捷键都跳过忙碌、认证或钥匙串异常和需核对指纹的主机。“刷新全部服务器”（⌘R）会一次性刷新暂停的主机。“仅重试失败的监控”（⇧⌘R）只重试已启用监控且实际采集失败的主机。
- 1.0.10 候选版可从摘要“查看明细”，逐台核对当时的结果及跳过原因。切换筛选或从详情返回后，可在“更多刷新选项”中重开“上次重试结果”。每个窗口只在内存保留最近提交的一批。再次重试请从当前仪表盘发起。
- Mac 仪表盘与机器页可用 `⌘F` 聚焦搜索，缩放窗口保留搜索输入与焦点。多选机器后可批量暂停或启用 SSH 自动监控；暂停保留快照、历史和会话，并允许单次手动刷新。
- 能力探测、SSH 延迟、最后成功时间、数据年龄和过期提示。
- Mac 中央监控调度器负责每服务器去重、优先级、封顶退避、低电量策略，以及 1–60 秒自动刷新或手动模式。
- 每服务器独立运行时状态、增量舰队汇总、首次快照等待界面；采集失败后保留最后成功数据。
- 移动端仪表盘区分在线、需关注、待检测和暂停监控；支持下拉刷新、仅重试异常机器、直接添加机器、网络速率和数据过期提示。iPad 使用自适应多列网格，辅助功能大字号下卡片纵向排列。
- 移动端切换功能页面时前台采集继续，最多并行 3 台，每台去重，连接关闭后才释放名额。设置可选手动模式，或每轮完成后 5 / 15 / 30 / 60 秒继续刷新。临时故障的重试间隔最高 5 分钟。
- 1.0.10 候选版的自动和批量采集（含下拉刷新）遇到首次信任或指纹变化时会静默中止。需要核实指纹、凭据或钥匙串的主机将暂停自动和批量重试。核实后在详情中“刷新这台服务器”，取得有效样本才会解除保护。编辑连接或共享凭据会让相关主机的旧请求和确认提示失效。
- 移动端开启自动监控时，样本达到 60 秒和三个有效刷新周期中的较大值才会提示过期。回到前台后留出同样长的等待时间，实际失败立即显示。手动模式保留上次成功时间，不随时间新增异常。
- 移动端编辑器支持暂停单台自动监控；删除机器会取消排队和运行中的监控并清理会话，旧结果不会重新写回。取消主机信任请求会关闭对应提示，不阻塞其他机器。

### 本地监控历史与 Data Gap

- 本地保存 CPU、内存、Load、Swap、磁盘和网络速率，并记录服务器 ID、采集时间、Collector/版本、数据质量和源数据年龄。
- 提供 24 小时、7 天、30 天和自定义历史范围；根据显示宽度自动选择原始值、1 分钟或 15 分钟分辨率。
- 采集缺口以明确阴影区显示，折线在缺口处断开，不用旧值连接出伪连续数据。
- 区分超时、服务器不可达、认证失败、主机指纹变化、Mac 睡眠、本机断网、Collector 停止、不支持和未知失败。
- 聚合保存 `min`/`max`/`avg`/`last`/`sampleCount`，并按可用像素数降采样，自动执行保留期和磁盘配额维护。
- Mac 历史查询分批读取并在后台处理图表，实时刷新保留已显示的曲线；历史清理与读取协调，存储统计独立加载。
- 默认保留 24 小时原始样本、30 天 1 分钟聚合和一年 15 分钟聚合；监控历史默认磁盘配额为 512 MiB。

首要支持 Ubuntu LTS 和 Debian Stable。AlmaLinux、Rocky Linux 属于按能力开放的兼容目标；除非后续兼容矩阵另有说明，Alpine/BusyBox 环境不在支持范围内。

### SSH 连接与安全

- Mac 使用系统 `/usr/bin/ssh`；iPhone/iPad 使用仓库内固定的 Citadel 0.12.1 原生 SSH 引擎。
- 两套引擎共同实现 `RemoteConnectionEngine` / `RemoteSession` 协议，统一命令、PTY Shell、SFTP、取消与关闭语义，同时保持已有 macOS 进程行为不变。
- 导入 SSH Config 并展示最终值、来源和不支持项；支持逐跳独立身份、信任和超时的 ProxyJump 多跳路线。
- 支持结构化 SOCKS5/HTTP CONNECT 代理及 Local、Remote、Dynamic 转发；默认回环监听，远端或广域监听必须确认。
- 密码、SSH 私钥、加密私钥口令及“私钥优先，密码回退”。
- 私钥可引用外部文件，也可导入 macOS Keychain。
- 密码、私钥内容和 Passphrase 不写入 SwiftData 数据库或命令行。
- 应用专属 `known_hosts`，支持首次指纹确认、密钥变化对比和可信主机管理。
- 已信任主机走 `known_hosts` 稳态快路径；只有首次使用、显式复核或主机密钥错误恢复时才执行 `ssh-keyscan`。
- 服务器可离线保存；SSH 测试结果使用独立弹窗反馈。
- iPhone/iPad 对未知或变化的主机密钥一律暂停并要求明确确认，不提供“接受所有主机”模式。
- 移动端仅开放密码与导入的 OpenSSH Ed25519/RSA 私钥；凭据使用“仅本设备可访问”的 Keychain 等级。外部密钥路径、SSH Agent、SSH Config、代理、跳板机与端口转发均隐藏。
- 本地 NIOSSH 0.3.6 已回移 Apple `31cdc3c` 修复，并为 [GHSA-998x-vgvp-xwpc](https://github.com/apple/swift-nio-ssh/security/advisories/GHSA-998x-vgvp-xwpc) 增加回归测试；安全门失败时移动端真实 SSH 不具备交付条件。

### 会话导入与导出

- 三端机器管理页可以批量导入 XShell、SecureCRT、MobaXterm、FinalShell、XTerminal、PuTTY、ServerDash JSON 与 OpenSSH Config。
- macOS 支持选择文件、目录或 ZIP，并可由用户主动检查已知的 SecureCRT、FinalShell、PuTTY 与 OpenSSH 配置位置；iPhone/iPad 通过系统“文件”选择器导入。
- 导入步骤：
  1. 在主机管理面板点击**「导入」**。
  2. 选择之前使用的终端工具或“自动识别”。
  3. 浏览并选择对应工具的配置文件、导出文件、目录或 ZIP。
  4. 预览将要导入的主机列表，确认无误后点击**「确定」**。
- 重复会话默认跳过且不会覆盖已有配置，也可以逐项选择“导入副本”。
- 明文密码导入默认关闭；明确开启后只保存到本设备 Keychain。XShell、MobaXterm、FinalShell 等客户端的专有加密密码不会被破解。
- 可导出 ServerDash 通用 JSON、OpenSSH Config、XShell、MobaXterm、XTerminal 与 PuTTY 文件。SecureCRT 和 FinalShell 原生导出在完成目标客户端实机验证前显示为“待验证”。
- 所有导出均排除密码、私钥正文、Passphrase、可信主机、终端/监控历史、代理、跳板机与端口转发；目标客户端中需要重新配置相关凭据。

| 客户端 / 格式 | 导入 | 导出 | 当前验证边界 |
| --- | --- | --- | --- |
| XShell 8 | `.xsh`、目录、ZIP | 无密码 `.xsh` ZIP | 已覆盖脱敏样本和 ServerDash 往返；真实 XShell 回导待执行 |
| SecureCRT 9.6+ | XML、CSV/文本向导、`Config/Sessions/*.ini` | 禁用 | 已覆盖脱敏样本；原生导出继续门控 |
| MobaXterm | `MobaXterm.ini`、`.mxtsessions` | `.mxtsessions` | 已覆盖脱敏样本和 ServerDash 往返；真实 MobaXterm 回导待执行 |
| FinalShell 3.9–4.6 | `conn/*.json`、目录、ZIP | 禁用 | 已覆盖脱敏样本；原生导出继续门控 |
| XTerminal | 官方 JSON 与文本格式 | JSON | 已覆盖官方语法样本和 ServerDash 往返；真实 XTerminal 回导待执行 |
| PuTTY 0.84 | UTF-16LE `.reg`、Unix 会话目录 | UTF-16LE `.reg` | 已覆盖脱敏样本和 ServerDash 往返；真实 PuTTY 回导待执行 |
| ServerDash | `com.serverdash.sessions` JSON v1 | JSON v1 | 自动化往返通过 |
| OpenSSH | 具体 `Host` 块 | SSH config | 自动化往返通过；`Include`、`Match`、代理、脚本和转发只报告，不复刻行为 |

导出步骤：

1. 在机器管理页点击**「导出」**。
2. 选择全部主机、指定分组或逐项选择主机。
3. 选择目标客户端；未完成实机验证的格式不可选择。
4. 选择保存位置，在目标客户端导入文件并重新配置凭据。

### 多会话终端

- 基于仓库内固定的 SwiftTerm 1.11.2；macOS 使用 OpenSSH PTY，iPhone 与 iPad 使用 Citadel PTY。
- 终端会话独立于 SwiftUI 页面生命周期，切换标签、服务器或功能页不会断开。
- 支持 ANSI、宽字符、`vim`、`top`、`htop`、`tmux` 等交互程序。
- 20 套本地浅色/深色主题及 macOS 已安装的等宽字体。
- 支持字号、行高、字间距、活动/非活动光标、闪烁、滚动条和 Terminal Bell。
- 全局外观仅影响新会话；运行中的会话可以独立即时调整。
- `⌘T` 新建终端；`⌘+` / `⌘=` 放大、`⌘-` 缩小当前会话字号，`⌘0` 恢复初始字号。
- `⌘F` 查找终端内容，`⌃Tab` / `⌃⇧Tab` 切换标签页，`⌘⇧,` 打开终端外观设置；菜单栏“终端”中可查看这些快捷键。
- `⌘⌥I` 显示状态 / 代码片段检查器：查看资源快照与过期提示，搜索、复制、插入或执行命令。执行和多行插入前确认，并锁定目标会话。
- iPhone 使用 SwiftTerm UIKit 全屏终端，状态与代码片段通过 Sheet 展示；iPad 可并排显示终端和检查器，并支持指针与硬件键盘输入。

### SFTP

- 文件和文件夹上传、下载。
- 新建文件/文件夹、重命名、移动和递归删除。
- 字节进度、速度、剩余时间、取消和失败重试。
- Mac 保留最近失败批次，可主动重试。重试固定原目标并重新检查同名冲突；能确定逐项结果时只重试未完成的项目，只有结果无法确定时才提示重新传输整个批次并请检查目标，因为部分项目可能已完成（重命名可能产生副本，跳过按目标是否存在判断）。远端源已变化的下载及结果不明的替换不提供重试，请刷新后重新选择。重试记录仅存内存，取消、成功或开始新批次后清除，不支持断点续传。
- 同名目标支持覆盖、跳过或自动重命名。
- 支持中文、空格和特殊字符路径，以及服务器默认进入目录。
- iPhone 使用紧凑列表，iPad 使用自适应网格；本地文件通过系统文件导入器/导出器访问，不保存外部安全作用域路径。

## 平台功能矩阵

| 能力 | macOS 14+ | iPhone / iPadOS 18+ |
| --- | --- | --- |
| 仪表盘与 Linux 监控 | 支持 | 支持；前台刷新 |
| 多远程终端 | 支持 | 支持；进入后台后中断 |
| RDP 远程桌面 | 开发实现；Windows 互操作仍待验证 | 不支持 |
| SFTP 浏览/上传/下载/重命名/移动/删除 | 支持 | 支持；通过“文件”导入导出 |
| 密码与导入私钥认证 | 支持 | 支持 |
| 多客户端会话导入/导出 | 支持文件、目录、ZIP 与主动本机发现 | 支持“文件”导入/导出 |
| 外部私钥路径 / SSH Agent / SSH Config | 支持 | 不支持 |
| 跳板机与 SOCKS5 / HTTP CONNECT 代理 | 支持 | 不支持 |
| Local / Remote / Dynamic 转发 | 支持 | 不支持 |
| 本地终端 | 支持 | 不支持 |
| WebDAV 加密配置同步 | 支持；默认关闭 | 不支持 |

### 性能与进程生命周期

- 三端浏览器每次视图更新只计算一次筛选与排序，排序字段预先读取，避免列表逐行重新排序和比较时反复读取 SwiftData。移动端监控响应解析在主线程之外执行。
- stdout/stderr 以受限的 32 KiB 分块消费，输出超限、超时、用户取消和自然退出保持不同结果语义。
- 取消针对应用拥有的进程组执行 TERM → KILL 升级，也可以只终止一台服务器的工作而不影响其他服务器。
- 1.0.3 的 macOS 退出流程先冻结远程编辑并按版本保存本地草稿。草稿写入失败时可以重试或取消退出；进入不可逆关闭阶段前，连接和后台服务保持运行。
- 草稿安全落盘后，单一协调器让同步、监控、隧道、受管进程、交互会话、文件传输和录制共享 8 秒绝对期限；退出超过 300 毫秒才显示原生进度层。
- 监控连接容量使用 continuation/FIFO 等待队列，不再轮询；任一槽位释放后立即补位。
- 中央调度器优先处理手动、选中和可见服务器，限制新连接启动速率，错峰重试，并在睡眠或断网时暂停监控。
- 固定名称且无运行时元数据的 OS Signpost 覆盖启动、数据库、监控、主机信任、子进程、仪表盘、终端和 SFTP 边界。

### 数据与诊断

- SwiftData 持久化服务器、身份、SSH 密钥引用、连接路线、转发规则、代码片段、可信主机、终端历史、监控样本、聚合和 Data Gap。
- VersionedSchema V1–V5；V5 新增分组、标签、VNC、串口、SSH 高级设置、目录同步任务及远端配置映射，同时保留既有连接 UUID 与凭据引用。升级前备份数据库；迁移失败时不会自动清空或重建。
- OSLog 按 App、Data、SSH、Monitoring、Terminal、SFTP 分类。
- 每台服务器独立事件日志及可复制、可预览的脱敏 SSH Diagnostics。
- 隐藏 IP 会覆盖界面、Markdown 和诊断；远端公网 IP／位置查询默认关闭，只有阅读说明并明确选择加入后才会启用，关闭时还会清理 ServerDash 的内存位置缓存。
- 性能标记及本轮涉及的诊断路径不记录主机、用户名、路径、命令、指纹或凭据。

完整更新记录见 [CHANGELOG.md](CHANGELOG.md)。

## 产品体验参考

以 [SwiftServer 产品页](https://swiftserver.app/)和[官方文档](https://swiftserver.app/docs)作为主要体验参考，优先对齐服务器组织、监控卡片、自适应多设备导航、终端检查器、SFTP 与连接诊断流程。ServerDash 保留自有品牌、实现、文案、资产和安全约束；参考不代表完整功能兼容，也不自动引入付费限制或 iCloud。

## 构建要求

- macOS 14 或更高版本
- `ServerDashMobile` 需要 iOS 或 iPadOS 18 及以上
- Xcode 26
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.45.4

项目使用仓库内的 `Vendor/SwiftTerm`、`Vendor/Citadel`、`Vendor/swift-nio-ssh` 与 `Vendor/ZIPFoundation` 本地 package；其传递依赖由 `Package.resolved` 固定。

## 开发与验证状态

**1.0.10（Build 15，未发布）** 为移动监控增加单台恢复流程，Mac 仪表盘可按窗口查看最近一批范围重试的逐台结果。本版不改变存储结构、凭据格式或固定依赖版本。

**1.0.9（Build 14）** 在 Mac 仪表盘增加“需要处理”筛选和范围重试。Mac 终端会先显示本地 Shell 的最后一段输出，再报告退出状态。已停止会话中待发送的输入不会传入新会话。发布脚本在编译前检查两种模拟器目的地，并为 ZIP 中的中文文件名标记 UTF-8 编码。详见 [1.0.9 发布说明](Docs/RELEASE_NOTES_1.0.9.md)。

1.0.8（Build 13）改善了 Mac 小窗口中连接路线、SSH 隧道、批量执行命令和导出 GIF 面板的布局，为终端工作区、外观设置和预览添加了独立的辅助功能标签。制作 DMG 和模拟器 ZIP 时，打包脚本统一设置副本的文件权限。移动端功能和 Mac 版 RDP 依赖与 1.0.7 相同。详见 [1.0.8 发布说明](Docs/RELEASE_NOTES_1.0.8.md)。

1.0.7（Build 12）是 Mac 版 RDP 的安全维护更新。内嵌 FreeRDP/WinPR 由 3.31.0 升级至 3.34.2，OpenSSL 由 3.5.8 升级至 3.5.10（3.5 LTS），纳入上游已发布的安全修复。启用的 RDP 构建选项与通道和 1.0.6 相同。v1.0.6 的 DMG 仍包含旧版依赖，使用 RDP 请选用 1.0.7 或更高版本。RDP 仍在开发中，尚未在真实 Windows 主机上测试。详见 [1.0.7 发布通知](Docs/RELEASE_NOTES_1.0.7.md)、[RDP 验收记录](Docs/RDP_QA.md)和 [v1.0.7 发布页](https://github.com/xk-7/ServerDash/releases/tag/v1.0.7)。

1.0.6（Build 11）是 1.0.5 的稳定性更新：删除主机时数据库删除保存成功前不会删除任何凭据，确认后发生变化的目标会被拒绝；编辑器拒绝过期表单；SFTP 逐项核验传输结果，下载不会覆盖传输期间新出现的文件，经确认的部分失败只重试未完成项目。详见 [1.0.6 发布通知](Docs/RELEASE_NOTES_1.0.6.md)。

1.0.5（Build 10）完善了 macOS 原生紧凑布局、稳定分组／标签筛选、SFTP 选择与滚动保留、编辑器搜索／撤销和本地 Shell 校验。批量启动查询、分批历史维护及浏览／搜索／高亮缓存减少重复计算，保留监控频率与连接生命周期。Swift 5.9、完整严格并发检查、SwiftData V5 和移动端功能保持不变；RDP 仍为开发中。详见 [1.0.5 发布通知](Docs/RELEASE_NOTES_1.0.5.md)、[分项性能结果](Docs/MAC_PERFORMANCE_QA.md)和[macOS 工作台验收记录](Docs/WORKBENCH_UI_QA.md)。

`ServerDashMobile` 测试覆盖共享会话迁移及终端行为、Citadel 连接、主机信任、前台监控、编辑与自适应布局。1.0.9 基线含 106 项移动测试。独立的 357 项 NIOSSH 测试已包含两项畸形 ECDSA 签名回归。实体设备 SSH/SFTP 和 VoiceOver 检查仍需单独执行，详见[移动端实机检查清单](Docs/MOBILE_DEVICE_TEST_CHECKLIST.md)。

已有 macOS S11 专业 SSH 路线与隧道保持可用，并继续使用系统 OpenSSH。生产多跳、认证代理、Remote Forward、硬件密钥和长时间稳定性仍需隔离环境或实机验证。

需求到代码的对应关系、各批次结果、验收覆盖和待实机项目见 [Docs/S11_IMPLEMENTATION_STATUS.md](Docs/S11_IMPLEMENTATION_STATUS.md)。

内部测试产品与架构约束见[架构决策索引](Docs/ArchitectureDecisions/README.md)和[1.0 范围与非目标](Docs/PRODUCT_SCOPE_1.0.md)。

`main` 是 Apple 产品主线。独立 Windows 客户端长期保留在 Windows 专用分支，
不会反向合入 `main`；macOS 连接远端 Windows 主机的 RDP 能力仍属于 Apple
应用。详见[分支政策](Docs/BRANCH_POLICY.md)。

## 运行

主工作区固定检出 `main`。功能与平台分支放在同级的
`<checkout-parent>/ServerDash-worktrees/`；`.build` 只存放可删除的构建产物，
不能再放注册的源码工作区。打开 Xcode 前可执行：

```bash
./Scripts/macos-dev.sh doctor
./Scripts/macos-dev.sh open
```

共享的 `ServerDash` Scheme 会在 Xcode 解析构建依赖图前自动准备固定版本的
RDP 依赖。首次构建会下载经过 SHA-256 校验的官方源码并编译 Mac 双架构；
后续工作区复用 `~/Library/Caches/com.serverdash.app/Native/RDP` 中通过校验的
产物，并保留当前与最近使用的上一套缓存。iOS Target 不链接这些库；来源与
许可证见 [RDP 依赖说明](Vendor/RDP/README.md)。

也可以单独准备或验证依赖：

```bash
./Scripts/macos-dev.sh bootstrap
./Scripts/ensure-rdp-dependencies.sh --verify-only
```

Mac 日常构建和测试统一通过包装脚本：

```bash
./Scripts/macos-dev.sh build Debug
./Scripts/macos-dev.sh test
./Scripts/macos-dev.sh test -only-testing:ServerDashTests
```

运行 `./Scripts/benchmark-macos.sh` 可测量隔离 Release 性能夹具（100／1,000 主机、10,000 文件、历史及编辑器／终端搜索）。[性能验收记录](Docs/MAC_PERFORMANCE_QA.md)说明各项计时范围；数据计算基准不替代真实窗口交互验收。

包装脚本和 Xcode 都使用共享 Scheme。不要直接运行
`xcodebuild -target ServerDash`，因为 Target 入口会绕过负责生成本地
XCFramework 的 Scheme pre-action；自定义命令行也必须使用 `-scheme ServerDash`。

构建通用 iPhone/iPad Simulator App：

```bash
xcodebuild \
  -project ServerDash.xcodeproj \
  -scheme ServerDashMobile \
  -destination 'generic/platform=iOS Simulator' \
  -onlyUsePackageVersionsFromResolvedFile \
  build
```

安装到 iPhone 或 iPad：在 Xcode 中选择 `ServerDashMobile`，设置开发团队，连接运行 iOS/iPadOS 18 及以上的设备后运行。可使用免费 Apple ID 进行本地开发签名，但受 Apple 常规 Provisioning 限制；本项目当前不提供 TestFlight 或 App Store 包。

仓库中的 Xcode 工程由 `project.yml` 生成。修改工程定义后运行
`xcodegen generate`，同时审查定义与生成结果，再运行
`./Scripts/macos-dev.sh generate-check` 确认两者没有漂移；普通源码修改不需要
重新生成。

生成无需 Apple Developer 账号的 Ad-hoc 测试 DMG：

```bash
./Scripts/build-test-dmg.sh
```

DMG 会输出到 `dist/`。在其他 Mac 上首次打开时，请按住 Control 点击 App 并选择“打开”，或在“系统设置 → 隐私与安全性”中允许运行。

DMG 脚本默认要求工作区干净、用于 Apple 构建且包含本地已知的
`origin/main`。正式发布脚本还要求当前位于 `main` 或与版本一致的分离标签，
核对工程及发布通知版本，并使用隔离缓存从源码构建 RDP。以下变量只允许用于
明确的诊断构建且会输出警告：`SERVERDASH_ALLOW_DIRTY=1`、
`SERVERDASH_ALLOW_STALE_BASE=1`、`SERVERDASH_ALLOW_NONRELEASE_BRANCH=1` 和
`SERVERDASH_RELEASE_USE_SHARED_RDP_CACHE=1`。分离 HEAD、Windows 分支和旧式
工作区的低频覆盖项可通过 `./Scripts/dev-doctor.sh --help` 查看。

按上述发布检查构建 macOS、iPhone Simulator、iPad Simulator 候选测试包，并验证无签名 iOS Device Release 编译。此命令不会对外发布。

```bash
./Scripts/build-release-artifacts.sh 1.0.10
```

构建需要兼容 iOS 运行时上的 **iPhone 17 Pro** 和 **iPad Air 11-inch (M3)** 模拟器。脚本按 UDID 选择两种可用目的地，缺少任意一种时会停止。默认版本为 1.0.10，产物和 SHA-256 校验文件输出到 `dist/v1.0.10/`。详见[模拟器安装说明](Docs/SIMULATOR_INSTALL.md)和[候选版说明](Docs/RELEASE_NOTES_1.0.10.md)。

## 项目结构

```text
Sources/                    SwiftUI 应用、连接服务和数据模型
Mobile/Sources/             原生 iPhone/iPad App、自适应 UI 与 Citadel 适配器
Mobile/Tests/               移动端连接、安全、信任与生命周期测试
Tests/                      单元与基础集成测试
Docs/                       架构决策、实施状态与发布记录
Resources/TerminalThemes/   本地终端主题与许可证说明
Vendor/SwiftTerm/           固定并扩展的 SwiftTerm 1.11.2
Vendor/Citadel/             本地固定 Citadel 0.12.1
Vendor/swift-nio-ssh/       本地固定 NIOSSH 0.3.6 与安全补丁
Vendor/ZIPFoundation/       固定 ZIPFoundation 0.9.20
project.yml                 XcodeGen 工程定义
```

## 技术栈

- UI：SwiftUI、Swift Charts、MapKit
- 数据：SwiftData
- 凭据：Security / Keychain Services、LocalAuthentication
- SSH/SFTP：macOS 系统 OpenSSH；iOS/iPadOS 使用 Citadel 0.12.1 + NIOSSH 0.3.6
- 终端：本地 SwiftTerm 1.11.2 package
- 日志：OSLog

## 分发与范围

macOS App 需要启动 OpenSSH/SFTP 子进程，因此继续关闭 App Sandbox。iOS/iPadOS App 使用自己的沙箱容器和独立 SwiftData V5 数据库，不与 Mac 同步；桌面连接类型在移动端仅作为共享元数据存在，不会进入连接或监控页面。移动端连接仅面向前台：回到前台后监控会重连；终端与中断传输必须由用户明确重启，不承诺恢复远程进程或断点续传。CloudKit、TestFlight、StoreKit、Widget、Live Activity、付费分层、7×24 告警和 Mosh 仍不在当前范围内。详见 [ADR-0005](Docs/ArchitectureDecisions/ADR-0005-native-ios-and-dual-ssh-engine.md)。
