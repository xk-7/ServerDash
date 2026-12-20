# macOS 工作台验收记录

本文件按日期保留各轮证据；旧版本的通过状态不自动沿用到新改动。当前性能优化迭代的状态见末尾「2026-09-27 macOS 整体响应性能优化验收基线」及 [性能验收记录](MAC_PERFORMANCE_QA.md)。

日期：2026-09-09。范围为本轮 macOS 原生工作台、共享 V5 模型、连接、文件和配置同步。界面保持 ServerDash 品牌、系统控件、语义配色与浅色/深色模式。

## 构建与测试

- macOS 最终全量验收：372 项测试通过，零失败，包含应用编译及链接。使用 `-collect-test-diagnostics never`，避免失败时生成庞大的系统日志归档。
- iPhone/iPad 通用模拟器构建通过，覆盖 arm64 与 x86_64。移动端只升级共享模型及能力白名单，没有新增桌面入口。
- macOS 测试结果：`.build/workbench-ui/Logs/Test/Test-ServerDash-2026.09.09_08-03-51-+0800.xcresult`；日志：`/tmp/serverdash-workbench-tests-3.log`。移动端日志：`/tmp/serverdash-workbench-mobile-build.log`。
- 界面夹具：`/tmp/serverdash-workbench-ui-qa/` 保存 32 张布局图、16 面板图、原生侧栏子图、生命周期检查点及可访问性诊断；系统临时目录下 `serverdash-file-ui-qa/` 保存 10 张文件相关浅深色图。夹具可由对应 XCTest 重新生成。

## 自动化隔离

SwiftData 使用内存容器或测试临时数据库，测试主机均为合成数据，关闭自动监控。文件服务在 XCTest 下使用每进程独立临时目录。工作台夹具关闭共享文件服务注册；SSH 控制器使用 `attachProcess: false`，不会连接已保存的主机。

服务测试仅使用本机临时文件、PTY、`sftp -D /usr/libexec/sftp-server`、固定 Python 程序、回环 SOCKS/HTTP 端点及 URLProtocol 响应。没有上传用户文件、连接真实 WebDAV 目录或修改真实服务器。

## 界面检查

- 主机网格和原生 Table：900×620、1440×900 与 1920×1080，浅色/深色；长中文名称、空数据、连接中、失败、离线和过期快照；窄窗口折叠分组辅助栏。
- 空状态包含六类客户端导入；设置页、监控过滤、综合/CPU/GPU/内存/磁盘/网络检查器均生成隔离截图。
- 文件完整页/紧凑检查器、多标签编辑器、本地副本上传、目录删除冲突分别检查明暗布局。
- 工作台隔离夹具生成 32 张布局图，另有 16 面板深色图与原生侧栏子视图诊断图。1920×1080 四张网格/列表图的分组栏、主机内容和工具栏布局正常；16 面板图确认 4×4 布局及深色终端背景。
- 截图限制：即使 NSHostingController 窗口可见，`cacheDisplay` 仍遗漏原生玻璃主侧栏的合成内容，整窗图该区域呈白色。原生列表记录有 12 行，单独缓存其子视图可见图标和选中行，但材质及部分文字仍不完整；这些诊断证明列表已挂载，不能代替主侧栏在实际应用窗口中的完整视觉验收。

## 生命周期与行为

- 1/4/16 SSH 面板夹具切换机器/终端页面、调整分隔比例、网格/放大布局、显示/切换/隐藏检查器，以及切换应用外观和终端主题。检查控制器、SwiftTerm 视图、连接代次、连接时间及输出保留；明确关闭后清理工作区。
- 可见隔离窗口检查每个终端可成为第一响应者、Tab 可达原生视图，以及导航 outline 和工具菜单的可访问性角色。进程内 NSHostingController 夹具无法可靠读取 SwiftUI 虚拟元素标签，连可见静态文本也返回空字符串，因此仅输出不完整标签诊断，不将命名、朗读顺序或完整键盘导航标记为通过。
- 本轮 1/4/16 面板共 50 个生命周期检查点通过；Tab 分别到达 2/5/17 个原生视图。三份 AX 诊断均记录零个可读标签、`manualVoiceOverRequired: true`，保留实际 VoiceOver 人工验收项。
- 批执行请求保存目标面板与端点，提交时重新核对已连接目标，焦点变化不会改变收件面板。
- 分组目录在数据库打开及主机保存/导入事务中维护；页面显示不保存配置。RDP 仅在真正连接成功时保存本机时间；串口编辑不打断当前会话，明确重连时读取最新配置，已删除记录不能重新连接。
- 文件关闭标签继续后台传输；远程编辑草稿、本地副本和目录任务由应用级控制器持有。RDP 活跃传输关闭仍需确认中断。
- 文件测试覆盖中文、空格、通配符字面路径、精确文件名、编码往返、远端变更冲突、权限保留、符号链接拒绝、复制/归档、删除版本校验、自动上传范围和目录任务迁移。
- 同步测试覆盖 V4→V5 原 UUID/凭据引用、重复导入/同步、并发修改、删除/重建冲突、错误密钥、条件写入失败及凭据排除。

## 真实设备验收

以下项目需相应设备或服务，不能由夹具结果替代：

- 实体串口拔插、占用恢复与不同驱动/高波特率。
- 系统屏幕共享与真实 VNC 服务端的启动/认证，以及现有 RDP 的 Windows 互操作。
- 真实 SSH 多因素认证、多跳代理和长时间 16 主机会话压力。
- 真实 WebDAV 服务强 ETag、双设备同步、断网恢复及恢复密钥交换。
- 实际 VoiceOver 的控件命名、朗读顺序、完整键盘导航和不同 macOS 辅助功能偏好。自动化仅验证可读取的原生角色与关键焦点路径；虚拟标签读取不完整，仍需实际应用中的人工朗读验收。

连接与文件的具体运行边界见 [连接说明](WORKBENCH_CONNECTIONS.md)、[文件说明](WORKBENCH_FILES.md) 和 [同步说明](WORKBENCH_SYNC.md)。

## 2026-09-11 日常体验优化复验

本次复验使用 `codex/mac-native-polish` 分支。macOS Debug 应用完成编译并运行全量测试，394 项全部通过、零失败；日志为 `/tmp/serverdash-mac-polish-final-tests.log`。`ServerDashMobile` 通用 iOS Simulator 目标兼容构建通过，日志为 `/tmp/serverdash-mac-polish-final-mobile-build.log`。本轮没有修改 SwiftData V5、同步包、凭据格式或移动端能力白名单。

Debug 隔离入口使用独立的 `ServerDashMacQA` 应用 target 和 `ServerDashMacQA` Scheme，Bundle ID 固定为 `com.serverdash.app.macqa`。夹具能力由该 target 的 `SERVERDASH_MAC_QA` 编译条件启用；生产 `ServerDash` 应用即使收到相同启动参数也无法进入夹具。`Scripts/prepare-mac-ui-fixture.sh` 直接构建专用 QA 应用，不再复制或改签生产产物。该入口使用内存 SwiftData、合成主机、文档网段地址、关闭的文件服务和不附加进程的 SSH 控制器；草稿、录制、AI 数据、可信主机及 UserDefaults 均指向隔离目录或独立域。真实应用数据库、设置、凭据、主机和网络连接没有参与窗口检查。

`ServerDashMacQAUITests` 使用真实应用窗口验证仪表盘、机器页和终端路由，并固定覆盖 900×620 最小窗口。可用 `xcodebuild -project ServerDash.xcodeproj -scheme ServerDashMacQA -destination 'platform=macOS' test` 运行；Scheme 与生产构建一样在构建前校验 RDP 依赖。

本轮 `.macqa` 路由还覆盖设置、AI、远程编辑器、导入／导出、SSH/RDP 等连接编辑器以及空白和错误状态；代表性启动用例覆盖 900×620 与 1440×900、浅色与深色参数。`ServerDashMacQA` 和 UI 测试的 `build-for-testing` 已通过，构建产物的 Bundle ID 已核对为 `com.serverdash.app.macqa`。本机执行 XCTest UI runtime 时，测试 Runner 在启用 automation mode 阶段等待 60 秒后超时；当时没有收集到足以判定 TCC 或其他宿主原因的证据，因此本轮没有把 XCUI runtime 标记为通过，也没有修改系统隐私权限。结果包位于 `/tmp/serverdash-macqa-derived/Logs/Test/`，需在可正常启动 UI Runner 的验收机复跑。

通过真实运行的应用窗口检查了 900×620 浅色、1440×900 深色及 1920×1080 浅色布局。900 宽度下分组栏自动收起，分组与标签作为筛选菜单显示，工具栏收进单一溢出菜单且显示／隐藏分组按钮仍可达；1440 宽度下分组层级、计数、完整工具栏和三列紧凑卡片同时可见。长中文主机名、在线、连接中、失败、离线、待检测及未知延迟状态均由真实 SwiftUI/AppKit 窗口显示。1920×1080 场景挂载 16 个持久 SSH 面板和可调右侧检查器；辅助功能树读取到 16 个连接状态、15 个分隔线，以及综合、CPU、GPU、内存、磁盘、网络、文件、AI、片段九类检查器入口。这里确认了控件标签可被辅助功能 API 读取，但没有运行 VoiceOver 实际朗读，因此 VoiceOver 仍保留为人工验收项。

1,000 台合成主机、48 个分组和 6 组等价查询的同步主线程基准中，旧的重复层级扫描与逐次排序耗时约 1,446.9 ms；投影一次构建及缓存排序耗时约 36.2 ms，语义结果一致；随后 100 次相同更新约 0.074 ms。编辑器基准使用 1,300,000 个 UTF-16 单元、50,000 行：靠近文件末尾的 100 次行号查询从约 2.559 s 降到 0.000042 s，30 次尾部编辑的行索引维护从约 2.359 s 降到 0.000100 s；大文件按设计跳过语法正则高亮。数值来自同一次全量测试运行，仅用于本机前后对比，不作为跨设备性能承诺。

新增回归覆盖工具栏唯一入口、分组栏窄宽切换偏好、筛选后选择清理、同目录刷新选择保留、目录失败原位重试、5–300 秒整数超时、Bundle 版本显示、SSH／本地／串口命令能力、终端搜索隔离、外观与窗口尺寸变化不重启 PTY、中文组合输入、光标／选择／撤销保留、版本化高亮任务及退出前草稿落盘。伪串口 PTY 和本地 `/bin/cat` 由测试进程创建；实体串口拔插、真实 VNC／RDP／WebDAV／SSH 服务和 VoiceOver 朗读未执行，继续按上一节列为设备验收项。

## 2026-09-13 v1.0.2 隐私与可靠性复验

本次复验使用 `codex/mac-privacy-reliability` 分支。位置查询迁移、SFTP 多选下载计划、主机错误脱敏和受管进程排空的 28 项聚焦测试全部通过；最终 macOS 全量测试执行 398 项，零失败。全量日志为 `/tmp/serverdash-v102-mac-final-tests.log`，结果包为 `.build/privacy-full-tests/Logs/Test/Test-ServerDash-2026.09.13_08-24-12-+0800.xcresult`。

全量测试重新生成 `/tmp/serverdash-workbench-ui-qa/` 中的 34 张隔离界面夹具图，其中包含浅色和深色安全设置页。检查确认服务器公网 IP 与大致位置查询默认关闭，启用前明确显示由受管服务器访问 ipinfo.io；SSH 主机密钥验证显示为始终启用，并提供可信主机管理入口。夹具继续使用内存数据、模拟服务及文档网段地址，不访问用户数据库、凭据或真实主机。

发布脚本成功完成 macOS 通用 Release、iPhone Simulator Release、iPad Simulator Release 和无签名 iOS Device Release 兼容构建。macOS 与两份模拟器应用均包含 arm64、x86_64，设备兼容构建为 arm64；三端 `CFBundleShortVersionString` 均为 1.0.2，`CFBundleVersion` 均为 7。macOS ad-hoc 签名通过 `codesign --verify --deep --strict`，DMG 通过 `hdiutil verify`，四项发布文件通过 SHA-256 校验。构建日志为 `/tmp/serverdash-v102-release-build.log`，产物位于 `dist/v1.0.2/`。

本轮没有修改 SwiftData V5、同步包、凭据格式、连接协议或移动端能力白名单。实体 iPhone/iPad、VoiceOver 实际朗读、实体串口、真实 VNC/RDP/SSH 服务及真实 WebDAV 双设备同步未执行，仍列为设备验收项。

## 2026-09-21 v1.0.4 构建自举、审查收口与 RDP 修复验收

本轮在 `main` 发布，版本元数据为 1.0.4（Build 9），Swift 语言模式保持 5.9。macOS 应用和测试目标继续启用 `SWIFT_STRICT_CONCURRENCY=complete`；SwiftData V5、同步包、凭据格式、连接协议及移动端能力白名单未改变。RDP 仍为开发中。

### 最终自动化证据

- GitHub Actions run `35564546008`（提交 `4d4d9fc`）通过 Strict build and tests 与 Main release smoke。
- 严格并发门禁要求第一方源码与测试编译告警为 0；RDP 原生探针随同一作业执行。
- 构建自举、缓存损坏/并发/保留策略的隔离测试见 `Docs/MAC_BUILD_RELIABILITY_QA.md`。
- 本版本新增或收紧的回归覆盖 hop 扫描 fail-closed、工作组 NLA 域名、自签发 RDP 证书链，以及 iOS 兼容目标不依赖 FreeRDP 符号。

### 发布构建与附件

- [x] `Scripts/build-release-artifacts.sh 1.0.4` 完成 macOS 通用 Release、iPhone Simulator Release、iPad Simulator Release 与无签名 iOS Device Release 兼容构建。最终产物位于 `dist/v1.0.4/`。构建日志为 `/tmp/serverdash-v104-release-build.log`。
- [x] macOS、模拟器与设备兼容 App 的 `CFBundleShortVersionString` 均为 1.0.4，`CFBundleVersion` 均为 9。
- [x] macOS 与模拟器二进制均包含 arm64、x86_64；无签名 iOS Device 兼容二进制为 arm64。
- [x] macOS 构建目录和挂载 DMG 内的 `ServerDash.app` 均通过 `codesign --verify --deep --strict`；签名为 ad-hoc。DMG 通过 `hdiutil verify`。
- [x] macOS DMG、两份模拟器 ZIP 与离线发布通知共四项文件均通过 `ServerDash-1.0.4-SHA256SUMS.txt` 回读校验。

### 现场验收

以下项目需要设备或真实服务，保持未通过状态：

- [ ] 实际 VoiceOver 朗读、顺序与完整键盘导航。
- [ ] 实体串口拔插、端口占用、异常断开、恢复和不同驱动/高波特率。
- [ ] 真实 SSH 多因素认证、VNC 系统屏幕共享、RDP Windows 互操作及长时间会话退出。
- [ ] 真实 WebDAV 强 ETag、双设备同步、冲突、断网恢复与恢复密钥交换。
- [ ] 实体 iPhone/iPad 的兼容性、前后台行为和辅助功能。

## 2026-09-21 macOS 原生界面与 Apple-only 主线验收

本轮使用 `codex/mac-native-ui-polish` 分支，继续保持系统字体、语义颜色和原生非玻璃视觉。产品版本仍为 1.0.4（Build 9）；SwiftData V5、同步包、凭据格式、连接协议和移动端界面均未改变。

### 自动化与构建

- 严格并发构建通过，第一方 `Sources`、`Tests`、`MacUITests` 和 `Native` 编译告警为 0。依赖告警实例为 SwiftTerm 87、ZIPFoundation 4、NIOSSH 0、Citadel 0；FreeRDP/WinPR 继续由 RDP bootstrap 单独记录。构建日志为 `.build/concurrency-gate/build.log`。
- macOS 全量测试执行 **473 项，全部通过、零失败**，用时 117.077 秒。日志为 `/tmp/serverdash-native-ui-final-tests.log`，结果包为 `.build/concurrency-gate/Logs/Test/Test-ServerDash-2026.09.21_18-46-56-+0800.xcresult`。
- Apple-only tracked-tree 门禁夹具 17/17 通过，开发工作区与发布诊断夹具 24/24 通过。检查覆盖 Windows 分支来源、大小写变体、Windows 产品目录、Windows 客户端工程格式、Windows 文档、脚本和发布工作流、未知根目录及非 Apple 平台声明；Apple 侧 RDP、FreeRDP/WinPR、远端 Windows 识别、证书夹具和相关文档继续允许。
- 通用 macOS Release 构建通过，应用包含 `x86_64` 与 `arm64`；日志为 `/tmp/serverdash-native-ui-final-release.log`。iOS Simulator 兼容构建通过并包含 `x86_64` 与 `arm64`，无签名 Device 构建通过并包含 `arm64`；日志分别为 `/tmp/serverdash-native-ui-final-mobile-sim.log` 和 `/tmp/serverdash-native-ui-final-mobile-device.log`。
- `ServerDashMacQA` 与 UI 测试完成 `build-for-testing`，Bundle ID 为 `com.serverdash.app.macqa`。隔离入口使用内存数据库、模拟状态、独立凭据域、临时 SSH 配置和禁用网络的服务配置，不访问用户数据库、凭据或真实主机。

### 界面、行为与性能

- QA 路由覆盖仪表盘、主机网格／列表、终端 1／4／16 面板、录制与资源页面、监控、SFTP、RDP、设置、AI、远程编辑、导入导出、连接编辑器、批执行、空状态和错误弹窗；快捷键用例覆盖 `⌘R`、`⌘⇧R`、`⌘N`、`⌘F`、`⌘W`、Escape 和 `⌘⌥I`。
- 真实隔离应用窗口已检查 900×620 的仪表盘、SSH 编辑器、导入预览、批执行和录制配置，以及 1920×1080 的 16 面板终端。最终 900×620 导入预览使用单栏候选列表与底部摘要，长来源名称不再逐字换行；批执行和录制配置的内容、原生取消／确认操作及键盘焦点均位于可用区内。缓存布局夹具只用于补充尺寸和语义检查，不代替这些真实窗口检查。
- 1,000 台主机、48 个分组和 6 组查询的同步主线程基准由 1,525.353 ms 降至 36.751 ms，100 次缓存更新耗时 0.0701 ms，语义结果一致。
- 10,000 项隔离 SFTP 列表的加载、隐藏文件切换、搜索及清除搜索总计 71.163 ms，并验证筛选后不可见选择会被移除。
- 1,300,000 个 UTF-16 单元、50,000 行的编辑器基准中，100 次尾部行号查询由 2.636 s 降至 0.0000363 s；30 次尾部编辑的行索引维护由 2.436 s 降至 0.0000972 s。
- 回归覆盖 Keychain 凭据保留与回滚、异步 lease 冲突、SSH 密钥正文与口令、路线 revision 变化、未来连接配置刷新，以及主题、布局、检查器和切页不重启既有会话控制器。

### 保留验收项

- 当前宿主的 XCTest UI runtime 在启用 automation mode 时超时；未确认是 TCC、Runner 签名还是其他启动故障。因此只标记 UI 测试 `build-for-testing` 通过，不标记完整 XCUI 矩阵通过，也没有修改系统隐私权限。
- 实际 VoiceOver 朗读、完整键盘遍历、实体串口、实体 iPhone/iPad 及真实 SSH、VNC、RDP、WebDAV 服务互通尚未执行。

GitHub [`Apple-only main protection` 规则集](https://github.com/xk-7/ServerDash/rules/23774515)已于 2026-09-23 通过只读 API 回读：状态为 `active`，目标为默认分支，要求 PR 和严格的 `Apple main scope / Validate Apple-only tree` 必需检查，只允许普通 merge，禁止强推与删除，`bypass_actors` 为空。

## 2026-09-13 v1.0.3 并发与退出可靠性验收

本轮使用 `codex/mac-concurrency-stability` 分支，版本元数据为 1.0.3（Build 8），Swift 语言模式保持 5.9。macOS 应用和测试目标启用 `SWIFT_STRICT_CONCURRENCY=complete`；SwiftData V5、同步包、凭据格式、连接协议及移动端能力白名单未改变。

### 最终自动化证据

- `Scripts/check-app-concurrency.sh` 在清空 DerivedData 后执行严格并发 `build-for-testing`，当前提交的第一方源码、测试及宏展开编译告警为 **0**。最终日志为 `/tmp/serverdash-v103-concurrency-final.log`。
- 同一门禁内记录的第三方告警实例为 SwiftTerm 87、ZIPFoundation 4、FreeRDP/WinPR 42，NIOSSH 0、Citadel 0。它们来自 vendored 或二进制依赖，只作信息记录，本轮没有修改依赖源码。
- 当前最终源码执行 macOS 全量测试 **411 项，全部通过、零失败**，测试用时 86.631 秒。日志为 `/tmp/serverdash-v103-mac-release-final.log`；结果包为 `.build/concurrency-gate/Logs/Test/Test-ServerDash-2026.09.13_15-49-42-+0800.xcresult`。
- 新增回归覆盖一次性 continuation 的自然退出/回调/超时竞争和单次恢复，退出草稿冻结、保存失败重试/取消、300 毫秒进度门限、共享 8 秒截止、强制终止、迟到回调、`.partial` 录制、并发日志脱敏、终端通知释放、RDP 启停、可信主机隔离及监控排序。

### 当前实现检查点

- 退出入口统一到 `MacTerminationDelegate`；草稿保存失败时先关闭进度层，再提供重试保存或取消退出。取消发生在全局关闭前，编辑状态可以恢复。
- 草稿保存成功后开始计算 8 秒绝对期限。目录同步、监控、隧道、受管进程、交互会话、文件传输和录制并行收尾；期限到达后取消剩余任务，迟到结果不再更新关闭报告。
- 进程和隧道在关闭时停止接收新任务，并区分正常完成、TERM/KILL 后强制完成及超时。录制排空使用通知和一次性 continuation，不阻塞 GCD 工作线程。
- 退出报告只包含固定组件、结果和耗时；事件写入在进入 OSLog 和最多 300 条的界面列表前脱敏。临时密钥材料在关闭收尾后清理。
- 隔离应用夹具输出 59 张 PNG 到 `/tmp/serverdash-workbench-ui-qa/`。退出进度层在 900×620、1440×900 与 1920×1080 三种窗口尺寸下分别验证浅色和深色，共六个组合；检查其作为无取消控件的 AppKit 模态键盘窗口、无关闭/默认按钮，并读取到“退出进度”和“退出状态”辅助功能标签。

### 发布构建与附件

- [x] `Scripts/build-release-artifacts.sh 1.0.3` 完成 macOS 通用 Release、iPhone Simulator Release、iPad Simulator Release 与无签名 iOS Device Release 兼容构建。最终产物位于 `dist/v1.0.3/`。
- [x] macOS、模拟器与设备兼容 App 的 `CFBundleShortVersionString` 均为 1.0.3，`CFBundleVersion` 均为 8。
- [x] macOS 与模拟器二进制均包含 arm64、x86_64；无签名 iOS Device 兼容二进制为 arm64。两份模拟器 App 均声明 `iPhoneSimulator`，`UIDeviceFamily` 同时包含 1 与 2。
- [x] macOS 构建目录和挂载 DMG 内的 `ServerDash.app` 均通过 `codesign --verify --deep --strict`；签名为 ad-hoc，`TeamIdentifier=not set`。DMG 通过 `hdiutil verify`，并包含 App 与 Applications 符号链接。
- [x] iPhone/iPad ZIP 均通过完整性测试；解包后顶层目录、`ServerDashMobile.app`、安装说明、版本、平台、设备族与架构均通过复核。
- [x] macOS DMG、两份模拟器 ZIP 与离线发布通知共四项文件均通过 `ServerDash-1.0.3-SHA256SUMS.txt` 回读校验。

首次完整发布构建日志 `/tmp/serverdash-v103-release-build.log` 跨架构/目标记录 SwiftTerm 16、NIOSSH 135、Citadel 54、FreeRDP/WinPR 84 次依赖告警，另有 4 次无 AppIntents 依赖的元数据跳过提示和 1 次既有移动端方向验证提示；ZIPFoundation 为 0。这些计数包含多个目标的重复编译。随后修正第一方原生 BOOL 与移动端日志调用告警，并用全部四种构建重新生成附件；最终重建日志 `/tmp/serverdash-v103-release-rebuild.log` 没有第一方源码告警。本轮按范围不改变移动端方向或功能。

### 现场验收

以下项目需要设备或真实服务，保持未通过状态：

- [ ] 实际 VoiceOver 朗读、顺序与完整键盘导航。
- [ ] 实体串口拔插、端口占用、异常断开、恢复和不同驱动/高波特率。
- [ ] 真实 SSH 多因素认证、VNC 系统屏幕共享、RDP Windows 互操作及长时间会话退出。
- [ ] 真实 WebDAV 强 ETag、双设备同步、冲突、断网恢复与恢复密钥交换。
- [ ] 实体 iPhone/iPad 的兼容性、前后台行为和辅助功能。

## 2026-09-23 macOS 界面与交互一致性复验

本轮工作分支为 `codex/mac-ui-consistency`。项目配置仍为 1.0.4（Build 9）；以下为本轮独立验收清单，不沿用先前版本的通过状态。

### 行为与性能

- [x] 仪表盘目录投影回归覆盖父子分组、空分组和标签、旧主机的默认分组、旧名称筛选迁移至目录 ID、跨页面改名后保持 ID 及删除后清除失效选择。真实窗口选择“生产环境”父组后显示 4/8 台主机，包含子组主机；筛选菜单显示空分组与空标签。
- [x] 搜索、标签和监控开关的组合筛选回归通过；“刷新全部”在 900×620 真实仪表盘窗口仍可见。筛选只计算主机投影，未触发监控调度；现有会话控制器生命周期回归包含在全量测试中。本轮未连接真实服务验证远端监控任务。
- [x] SFTP 真实浏览器在 900×620 与 1440×900 间原位缩放：宽窄两种操作栏、列显示随实际内容宽度切换，长中文路径和搜索始终可见。往返缩放后同一个表格保持“应用配置-15.txt”选中，滚动条值保持为 1。窄窗更多菜单包含上传、下载和隐藏文件等操作；权限与压缩原生弹窗可打开，非法权限值原位报错并聚焦输入框。控制器未因布局切换重建，未连接真实 SFTP 服务。
- [x] 终端与快捷键分类使用 grouped Form；真实窄窗终端外观预览在编辑区下方可展开/收起，宽窗改为左右排列。现有设置绑定与终端会话生命周期回归通过；未对真实 PTY 会话执行本轮窗口缩放验收。
- [x] 隔离数据操作基准在 M1、16 GB 内存、macOS 26.3.2、Xcode 26.3 上完成：Dashboard 1,000 台合成主机与 48 个分组的投影构建耗时 16.138 ms，5 次查询耗时 33.556 ms，总计 49.694 ms；SFTP 10,000 项相关操作总计 60.234 ms。这些数字不包含 UI 绘制、滚动或网络，测试范围与旧基线不同，不能直接作同比结论。

### 隔离窗口与构建

- [x] `ServerDashMacQA` 的 SFTP 路由现在挂载真实 `SFTPBrowserView`、合成控制器和文件表格，控制器不自动连接；设置分类启动参数可进入终端、快捷键及其他分类。夹具仍使用内存数据库、隔离凭据域及禁用网络的连接入口。
- [x] 真实隔离应用窗口检查了仪表盘和 SFTP 的 900×620、1440×900 浅色与深色四种组合，以及全部九个设置分类在同样四种组合下的布局。检查包含长中文路径、表单焦点、文件菜单、弹窗、折叠预览和辅助功能树中控件名称/标识；未以缓存截图替代真实窗口。
- [x] 严格并发 `build-for-testing` 通过，项目自有代码编译告警为 0；macOS 全量测试 **482/482** 通过。日志分别为 `.build/concurrency-gate/build.log` 和 `.build/ui-consistency-results/macos-full.log`。Xcode 工程生成检查通过，Apple-only tracked-tree 夹具 **17/17** 通过。
- [x] 通用无签名 Mac Release 构建及 `verify-ci-release.sh` 架构/动态链接路径检查通过；iOS Simulator Release 和无签名 Device Release 兼容构建通过。日志位于 `.build/ui-consistency-results/macos-release.log`、`ios-simulator-release.log` 和 `ios-device-release.log`。
- [ ] XCUI 运行时矩阵。测试目标已在严格并发门禁中成功编译，但本机 `test-without-building` 在测试进程建立连接前被 signal kill，结果包显示 `passedTests: 0` 和 “Early unexpected exit, operation never finished bootstrapping”。结果包为 `.build/ui-consistency-results/macqa-targeted.xcresult`；原因尚未确认，不能标记 XCUI 运行时通过。

实际 VoiceOver 朗读、实体串口、实体 iPhone/iPad，以及真实 SSH、VNC、RDP、WebDAV 服务互通尚未在本轮执行，继续保留为设备验收项。

## 2026-09-25 macOS 核心页面密度与交互完善验收

本轮继续使用原生非玻璃外观，版本保持 1.0.4（Build 9）。以下项目只有在对应构建、测试或真实窗口检查完成后才能勾选。

### 隔离 QA 与故障诊断

- [x] QA 五文档长中文标签场景中，第五个选中标签自动滚入可见区；900×620 窗口内搜索 `server` 显示“1 / 2 处”，不存在的词显示“无匹配”。25 项 SFTP 夹具从 900×620 放大至 1440×900 再缩回，已选“应用配置-15.txt”和滚动锚点保持。
- [x] 签名 QA 应用中的 1,000 主机夹具实际显示 1,003 台（含三个额外协议示例）。1440×900 原生表格滚动三页后选中 `fixture@192.0.2.49:22`，经真实侧栏“机器→仪表盘→机器”往返，辅助功能树仍报告“已选 1 台”、同一行为 selected，滚动条仍在约 0.05549；缩至 900×620 后选择保持，首行仍在附近的 `.40` 主机。选择状态已由应用级内容视图持有，不依赖重新创建的机器页。
- [x] 25 项 SFTP 浏览器的控制器由 QA 根视图持有；选中“应用配置-15.txt”并滚动后，经 SFTP→设置→SFTP 路由重挂，辅助功能树仍报告相同选中项与滚动锚点。原生表格列配置及锚点由浏览控制器持有，原位缩放和重挂均不触发远端连接。
- [ ] 使用真实 `ServerDashMacQA` 窗口检查仪表盘、机器网格/列表、终端检查器、SFTP、编辑器及九个设置分类：900×620、1440×900 的浅色和深色，以及 1920×1080 宽屏。记录长中英文、空/加载/失败状态、键盘焦点和辅助功能树中的标签；实际 VoiceOver 朗读需另行验收。
- [x] 已在真实 `.macqa` 窗口完成部分逐项检查：900×620 浅色/深色仪表盘的总览、全宽搜索、筛选菜单、首行卡片和底部终端/失败重试操作均可见；同尺寸深色机器网格的搜索、筛选、长名称提示与首行快速连接可见。1440×900 浅色/深色仪表盘，以及深色机器网格/列表显示完整；机器列表为单一原生 `Table`，辅助功能树提供列头与行选择。900×620 浅色 SFTP 路径与搜索始终可见，权限/所有者列已隐藏，文件行可以选择；编辑器输入无结果查询后出现“搜索结果：无匹配”。这些是实际窗口截图与 AX 树观察，不代表尚未逐项检查的页面/尺寸通过。
- [x] 设置页九个分类均在真实 QA 应用的 900×620、1440×900 浅色与深色组合中打开并读取辅助功能树；各分类分组标题和主要控件可达。另目视检查 900×620 深色终端设置的分组表单和上下排列，以及 1440×900 浅色终端设置的左右编辑/预览，均未见裁切。无效本地 Shell 草稿显示原位错误，保存按钮现只在路径有效且草稿有变更时启用；取消恢复有效配置。实际 VoiceOver 朗读和完整键盘遍历仍未执行。
- [x] 最终增量签名 QA 构建 `/tmp/serverdash-mac-ui-density-qa-shell-final.log` 通过，App 与 Runner 均通过 `codesign --verify --deep --strict`。真实终端设置窗口输入 `/definitely/missing/shell` 后，辅助功能树显示原位错误且“保存”为 disabled；改为 `/bin/sh` 后“保存”可用；点击“取消”后路径恢复为空，“保存”再次禁用。测试过程未提交草稿或改动有效 Shell 配置。
- [x] 以 ad-hoc 签名的独立 Debug 构建运行单个 XCUI smoke test，并核对 QA App 与 Runner 的 `codesign --verify --deep --strict`。Runner PID 91000 已启动，测试方法执行前在 `enabling automation mode` 等待 60.04 秒后超时（22:29:20.636–22:30:20.675）；结果包 `.build/macqa-signed-smoke.xcresult` 为 `passedTests: 0`。`testmanagerd.log` 记录了对 Runner 的授权请求及 `result:error 1: (null)`，限定进程的 `tccd` 日志未出现明确拒绝；证据不足以判定 TCC、签名或宿主服务哪一项是根因。先前 2026-09-23 的 bootstrap 前 signal kill 是不同观察结果。本机 XCUI runtime 继续标为**未通过**，未修改系统隐私权限，也未执行其余 XCUI 断言。
- [x] 10,000 项 SFTP 真实窗口暴露数据基准未覆盖的 UI 卡顿：清除搜索曾超过 20 秒，进程采样显示主线程在原生表格自动行高计算中反复创建 SwiftUI 单元格。SFTP 表格单独采用 30pt 固定行高后，同一签名 QA 窗口搜索末项耗时 1.459 秒、清除搜索 1.750 秒、滚动三页 1.705 秒（均包含 CUA 操作及辅助功能树读取）；25 项 900×620 浅色和深色截图确认行高、文本与选中态可读。原始卡顿采样保留在 `/tmp/serverdash-sftp-10000-hang.sample.txt`；共享表格桥默认不固定行高，机器列表未受影响。

### 该轮回归与构建结果

- [x] 最终源码的严格并发 `build-for-testing` 与第一方零告警检查通过；`test-without-building` 运行 **497 项 macOS 测试，497 项通过、0 失败**。结果包 `.build/final-macos-tests-20260925-frozen-v2.xcresult`，日志 `/tmp/serverdash-mac-ui-density-strict-build-final-frozen-v2.log` 和 `/tmp/serverdash-mac-ui-density-macos-tests-final-frozen-v2.log`。
- [x] 通用 Mac Release 构建通过，`ServerDash` 与 RDP archive 均为 `x86_64 arm64`；`Scripts/verify-ci-release.sh` 的架构及动态链接路径检查通过。iOS Simulator Release 为 `iPhoneSimulator` 平台、`x86_64 arm64`；无签名 Device Release 为 `iPhoneOS` 平台、`arm64`，签名检查确认未签名。日志分别为 `/tmp/serverdash-mac-ui-density-macos-release-final-frozen-v2.log`、`/tmp/serverdash-mac-ui-density-ios-simulator-release-final-frozen-v2.log` 和 `/tmp/serverdash-mac-ui-density-ios-device-release-final-frozen-v2.log`。三项构建均为第一方 0 告警、0 错误；Mac 的 1 条警告仅为无 AppIntents 依赖时跳过元数据提取，移动端无告警。
- [x] 隔离内存基准：1,000 主机、48 分组、6 次机器页查询，旧逐行层级/排序计算占主线程 1752.366 ms，新投影含建立成本为 38.810 ms，缓存的 100 次状态更新为 0.085 ms；同一夹具的结果语义相等。仪表盘投影建立 16.641 ms、5 次查询 40.743 ms。10,000 项 SFTP 列表建立 14.704 ms、显示隐藏文件 11.113 ms、再次隐藏 11.023 ms、搜索 22.450 ms、清除搜索 10.794 ms，合计 70.084 ms；均在主线程执行，选择清理断言通过。数据源分别为系统临时目录的 `serverdash-mac-browser-benchmark.json`、`serverdash-dashboard-filter-benchmark.json` 和 `/tmp/serverdash-sftp-list-benchmark.json`。这些数字不包含 SwiftUI 绘制、窗口滚动或网络；真实窗口交互另行记录，不与旧口径直接同比。
- [x] `Scripts/test-apple-main-scope.sh` 17/17 通过；`Scripts/macos-dev.sh generate-check` 确认分支基线、1.0.4（Build 9）、生成工程与 RDP 缓存有效，并报告 0 条开发检查告警。


## 2026-09-27 macOS 整体响应性能优化验收基线

本轮使用 `codex/mac-performance-polish`，基于 `e4d6b84`，版本仍为 1.0.4（Build 9）。范围为启动查询、历史维护、仪表盘投影、SFTP 列表、编辑搜索和终端高亮；保持原生外观、监控频率、连接生命周期及现有持久化/同步/凭据/协议格式，移动端仅做兼容构建。

### 已完成的自动化验证

以下为 SFTP 表格桥及编辑器撤销路由修复后的结果，取代该轮先前 547 项测试的基线；日志名称不代表其余真实窗口检查已经完成。

- [x] `/tmp/serverdash-performance-postfix-strict.log` 和后续 `/tmp/serverdash-performance-native-final-strict.log` 的严格并发 `build-for-testing` 通过，第一方编译告警为 **0**。此结论针对编译告警，不表示布局夹具运行时没有诊断输出。
- [x] macOS 全量测试执行 **557 项，跳过 1 项，失败 0 项**，用时 171.181 秒。日志 `/tmp/serverdash-performance-postfix-tests.log`；结果包 `/tmp/serverdash-performance-postfix-tests.xcresult`。跳过项为需显式设置 `SERVERDASH_RUN_LARGE_BENCHMARKS=1` 的大历史基准，已在单独的完整 Release 性能运行中通过。
- [x] 最终原生表格/编辑器相关回归选择执行 **33 项，失败 0 项**，用时 7.413 秒，见 `/tmp/serverdash-performance-native-final-regression.log`。这些属于普通 XCTest，不是 XCUI 运行通过。
- [x] 通用 macOS Release、iOS Simulator Release 与无签名 iOS Device 兼容构建通过，日志分别为 `/tmp/serverdash-performance-postfix-macos-release.log`、`/tmp/serverdash-performance-postfix-ios-simulator.log`、`/tmp/serverdash-performance-postfix-ios-device.log`。`/tmp/serverdash-performance-postfix-release-verification.log` 确认通用架构、动态链接路径和 `LC_RPATH` 检查通过。
- [x] `/tmp/serverdash-performance-postfix-generate-check.log` 确认生成工程、分支基线、版本及 RDP 缓存有效，开发检查告警为 0。
- [x] 同机器、同工具链、同 Release 优化配置下完成旧算法回放与新实现的计算热点对照：完整性能测试 **31 项全部通过**，交互预热 3 次、采样 30 次，启动采样 10 次。夹具含 100/1,000 主机、10,000 文件、10,000/100,000 历史样本、1.3M/约 8 MiB 文本及 1/4/16 终端面板。各配对计算热点 P95 降幅均达到 30%；具体中位数、P95、主线程范围、内存口径及原始结果见 [性能验收记录](MAC_PERFORMANCE_QA.md)。计算结果不能替代实际窗口耗时。

### SFTP 原生窗口基准及采样

此前真实 `.macqa` SFTP 窗口出现行高/尺寸反馈循环：`/tmp/serverdash-performance-qa-hang.sample.txt` 于 15:20:36（+0800）记录主线程反复进入 `NSTableView.setRowHeight` 与行框更新，物理占用及峰值均为 **2.9 GB**。表格桥随后已修复。2026-09-25 的自动行高问题、对应固定行高改动及当时窗口耗时仍仅作历史证据，不能替代本轮复验。

- [x] 在 1440×900、浅色、10,000 项文件的真实隔离 Release QA 窗口完成搜索/清除基准，两侧均为预热 3 次后测量 30 次。[ui-baseline.json](Performance/2026-09-27/ui-baseline.json) 保留源文件的全部 33 个原始样本，统计时排除最前 3 次；[ui-optimized.json](Performance/2026-09-27/ui-optimized.json) 的源文件已排除预热，只含 30 次。两份记录保留原始顺序、来源哈希及统一的测量范围。
- 搜索 CUA/AX 中位数 **1066.5 → 1382.5 ms，变慢 29.6%**；P95 **1479 → 1489 ms，变慢 0.7%**。清除搜索中位数 **1997 → 5838 ms，变慢 192.3%**；P95 **6034 → 6262 ms，变慢 3.8%**。两次运行都从早期较低延迟逐步进入后段约 6 秒的清除/完整辅助功能快照阶段，新运行后段占比更高。**这组实际交互结果不支持原生界面提速的结论。** 它包含 CUA 调度与完整 AX 树读取，不能直接解释为 App 主线程或事件到画面的耗时，也不能单凭它判定稳定的主线程退化。
- [x] `/tmp/serverdash-performance-optimized-interaction.sample.txt` 以 10 ms 间隔采样 120 秒，实际操作 epoch **1790500120584–1790500151755**（17:08:40.584–17:09:11.755 +0800）位于从 17:07:42.263 开始的采样窗口内。主线程 10,747 个样本中最大的分支为事件循环等待（8,430 个），主要活动分支为辅助功能层级调用；该次实际操作采样中**未观察到此前 rowHeight/尺寸递归循环**。这不等价于完整长任务轨迹或全部窗口矩阵通过。
- 基线活动采样 `/tmp/serverdash-performance-baseline-active.sample.txt` 的峰值物理占用为 **184.4 MiB**，当前活动采样为 **194.3 MiB（增加 5.4%）**，当前占用为 174.5 MiB。它们是 QA App 进程采样，和性能测试的 XCTest 宿主累计峰值口径不同；不宣称内存下降。

### 实际窗口与 XCUI 范围

本轮重新运行了 ad-hoc 签名 QA Runner 的单项 smoke test，但 Runner 在启用 automation mode 时超时，**0 项通过、1 个初始化失败**，xcodebuild 退出码 **65**，测试操作持续 **80.882 秒（约 80.9 秒）**；测试方法没有执行。日志 `/tmp/serverdash-performance-xcui-smoke.log`、结果包 `/tmp/serverdash-performance-xcui-smoke.xcresult` 和退出码 `/tmp/serverdash-performance-xcui-smoke-exit.txt` 保留。XCUI runtime 继续标记为**未通过**；原生窗口 CUA、普通 XCTest 与构建通过分别记录，不作替代。

- [x] 仪表盘、SFTP 实际窗口覆盖 900×620 / 1440×900 浅深色。刷新入口、搜索/路径焦点、长中文和表头首行可见；SFTP 宽窄切换保留已选行，无匹配筛选清除选择及锚点，深位滚动在缩放后恢复。尺寸来自 QA 原生窗口预设，系统标题栏及弹出面板可能扩大截图边界。
- [x] 编辑器实际窗口检查 900×620 浅色、1440×900 深色、长标签、⌘F/Return/Escape、中文文本输入和真正的 ⌘Z 撤销；1.3M / 8 MiB 文档的搜索可到达超过一万计数上限的末尾匹配。
- [x] 1/4/16 合成终端面板在 900×620 深色、1440×900 浅色之间切换仍显示相同连接面板，⌘⌥I 能打开紧凑检查器。真实控制器/进程代次、本地及串口 PTY、marked text 不被改写由回归测试验证，不由截图推断。
- [x] Apple-only tree 检查与 17/17 门禁夹具通过；生成工程一致性通过。

实际中文输入法组合输入本轮未手工验证，中文粘贴不等价于 IME 验收；marked text 回归测试通过。分支交付、PR 检查与普通合并状态以关联 PR 为准；本轮不创建标签或 Release。

宿主 automation mode 超时的根因仍未确诊，不能写成已确认的 TCC 拒绝；未绕过系统隐私权限。实际 VoiceOver 朗读、实体设备与真实远端服务互通也不在本轮已完成项目中。

## 2026-09-29 macOS 全应用紧凑布局验收

本轮调整页面排版与内部布局接口，保留现有导航、布局偏好、数据模型及存储格式。macOS 公共容器按实际内容宽度决定横向结构，窗口高度仅调整密度；外边距仍为 16/22 pt。数据页面取消 1200 pt 限宽，资源页面保留 960 pt，设置保留 720/960 pt。

### 本轮实现与行为覆盖

- 仪表盘和机器宫格继续懒加载，标题、摘要、备注、标签与页脚预留一致区域；等待、失败及正常监控状态不再改变摘要区域高度。监控继续采用 330 pt 最小列宽、16 pt 间距及同行等高，末行靠左。
- 机器分组栏仍以用户偏好及 900 pt 内容宽度为门槛；筛选使用扣除分组栏后的宽度。760–899 pt 内容区仍可通过组织筛选菜单访问分组，关闭分组栏不强制使用紧凑工具条。
- 资源长名称、指纹和认证信息在窄幅下分行；连接表单按实际宽度改变字段排列。页头、搜索、空状态及正文共用同一内容轨道。真实窗口复核发现的“已保存路线”空态半宽问题已修复。
- 录制内容区小于 760 pt 时切换列表/回放，播放器由库视图持有。新增测试覆盖宽度边界、返回列表、再次打开相同选择及删除选择；真实窗口在 900×620 → 1440×900 → 900×620 往返后，所选离线录制和 00:00:02 进度保持。返回列表后再返回当前回放，进度也保持。
- GIF 导出弹窗的开始/结束字段分行、说明可换行、预览按可用宽度缩放，正文可滚动，取消/导出操作留在固定区域。真实窄窗复验已消除原有右侧裁切；截图夹具补充 520×420 浅色/深色。
- 终端、SFTP、编辑器、RDP 和 AI 只调整周边工具栏、状态与输入区域间距。会话控制器、原生内容视图与 SFTP 30 pt 行高实现保持原样。

### 视觉证据与范围

- 工作台截图夹具覆盖 900×620、1080×760、1440×900、1920×1080 浅色/深色，包含机器宫格/列表、仪表盘、资源、连接、录制、监控、SFTP、RDP，另含设置、检查器、空数据与失败状态。产物及清单位于 `/tmp/serverdash-workbench-ui-qa/`；录制弹窗位于 `/var/folders/11/f3fq3xs53s5dp4x252zb3zxm0000gn/T/serverdash-recording-qa/`。
- 逐张抽查数据页的 900/1920 pt 浅深色截图：仪表盘从 2 列增至 5 列，机器宫格从 2 列增至 4 列，监控从 1 列增至 4 列；同行底边和页脚对齐。长中文、不同连接状态与协议未造成错位。
- 使用单独的 `ServerDashMacQA.app` 进行真实窗口与点击复验，检查最小窗口侧栏、机器筛选、录制导航/进度、身份、密钥、可信主机长名称与指纹，以及宽屏连接卡片。QA 数据库在内存中，显示用密钥没有私钥材料，不写钥匙串或主机信任文件，也不连接远端。
- 缓存截图不能完整绘制原生侧栏合成层，部分图片侧栏留白；真实窗口的侧栏显示正常。四尺寸截图矩阵与真实窗口抽查分别记录，不宣称逐项完成全部尺寸的真实点击矩阵。
- 本轮未重新运行 XCUI runtime；上一轮的 automation mode 初始化超时仍作为已知验收环境限制，不能记为本轮 XCUI 通过。实际 VoiceOver 朗读、中文输入法组合输入、实体设备及真实远端服务互通未在本轮手工执行。普通 XCTest、截图和原生窗口检查不替代这些项目。

### 最终构建与回归

- 最终 macOS 全量普通 XCTest：**563 项，1 项跳过，0 失败**，测试用时 254.254 秒。包含布局配置、设置、录制、文件/编辑器及 1/4/16 原生终端面板生命周期与焦点回归。跳过项为需显式开启 `SERVERDASH_RUN_LARGE_BENCHMARKS=1` 的大历史基准。日志 `/tmp/serverdash-ui-layout-tests.log`；结果包 `.build/workspace-tests/Logs/Test/Test-ServerDash-2026.09.29_09-06-35-+0800.xcresult`。
- 最终工作台截图夹具生成 **126 张 PNG**；长名称资源数据、连接空态撑满和紧凑 GIF 导出弹窗均已复核。缓存截图中的 SceneStorage/原生合成层限制不用于判定导航偏好或真实点击行为。
- 最终 `ServerDashMacQA` 构建通过，日志 `/tmp/serverdash-ui-layout-qa-build.log`。iOS Simulator 兼容构建通过，日志 `/tmp/serverdash-ui-layout-mobile-build.log`；macOS 以外的公共页头原有尺寸与间距保留。
- `git diff --check` 通过。此次未修改工程结构或引入依赖。

## 2026-09-30 页面密度与重复信息打磨

在上一轮布局基础上继续减少重复信息和纵向留白，保持原有功能入口、状态所有权及监控卡片同行等高。

- 机器卡片将名称、地址、系统信息按 4 pt 分组，组间距为 8 pt；分组与标签共享一行并保留完整提示。备注仍预留紧凑一行/常规两行，不随空内容或连接状态跳动。
- 仪表盘统计标题与数值同行，说明置于下一行。监控工具条按内容实际宽度选择并排或换行，能容纳完整操作时不再因固定宽度门槛强制增加一排。
- SFTP 宽幅路径、搜索和操作合为一排，窄幅保留两排；使用 `AnyLayout` 保持输入框身份，搜索宽度为 220 pt，路径使用剩余空间。原生表格和 30 pt 行高不变。
- 远程编辑器标签负责显示文件名，正文顶部只显示服务器及路径；进度和忙碌说明集中到底栏，完整路径与状态可通过提示查看。
- AI 检查器复用外层的服务器标题，保留模式、提供商、模型、目标地址和授权提示。可用高度不足 680 pt 时，输入框最多显示五行，其余内容可在输入框内滚动，草稿不被裁掉。新增 340×520 浅色、390×520 深色截图包含八行草稿。
- 身份与密钥页保留页头主操作，移除空态中的重复按钮，空态最小高度从 240/360 pt 收紧为 180/240 pt，内容仍可自然撑高。

### 本轮验收

- `ServerDashMacQA` 构建通过；macOS 全量普通 XCTest **563 项，1 项跳过，0 失败**，测试用时 286.432 秒。包含布局、设置、文件/编辑器、录制及 1/4/16 终端面板回归。跳过项仍为需要显式开启的大历史基准。日志分别保留在 `/tmp/serverdash-ui-density-2026-09-30-qa-build.log`、`/tmp/serverdash-ui-density-2026-09-30-tests.log`；结果包 `.build/workspace-tests/Logs/Test/Test-ServerDash-2026.09.30_14-26-08-+0800.xcresult`。
- 重新生成工作台 **126 张 PNG** 与 AI **6 张 PNG**。抽查窄幅监控、深色机器、宽屏仪表盘，以及新增矮窗口 AI 长草稿截图：同行边缘与页脚对齐，宽屏仪表盘保留五列；AI 的目标地址、授权提示和操作可见。工作台清单仍位于 `/tmp/serverdash-workbench-ui-qa/manifest.json`，AI 图片位于 `/var/folders/11/f3fq3xs53s5dp4x252zb3zxm0000gn/T/serverdash-ai-qa/`。
- 真实隔离 QA SFTP 窗口在 1440×900、900×620、1080×760 之间切换，确认工具栏单排/双排切换后搜索内容“配置”、输入焦点、选中文件及路径滚动锚点保留。底层表格未被替换。
- 真实编辑器在 900×620 与 1080×760 间缩放后，选中标签、本地草稿及正文焦点保留；实际执行 ⌘Z 恢复原文。长中文标签可横向滚动，服务器/路径只出现一次，底部操作完整可见。本轮仅操作合成草稿，没有保存至远端。
- 本轮增量只修改 macOS 页面及测试，未再改共享设计组件；移动端兼容构建沿用上一轮结果。`git diff --check` 通过。
- 本轮未重跑 XCUI runtime，上一轮 automation mode 初始化超时仍为已知环境限制。实际 VoiceOver、中文输入法组合输入及真实远端互通未手工执行；截图、普通 XCTest 与原生窗口检查不替代这些项目。

## 2026-10-07 macOS 性能、搜索与常用操作优化

基于当前未提交页面改动继续实施，版本保持 **1.0.5（Build 10）**。SwiftData V5、配置同步和凭据格式不变；移动端继续使用原同步历史查询接口。SFTP 重传按整个批次重新执行，不提供断点续传。

### 实现与自动化覆盖

- 历史服务新增异步查询：专属 MainActor SwiftData context 以 UUID 游标、固定上界、每页最多 256 条读取；后台只接收值类型并完成解码、排序、线性缺口扫描和降采样。读取与清理互斥且维护有预留顺序，取消及退出释放资格。窗口条件切换取消旧查询，实时刷新单飞合并，后续刷新保留旧图，存储摘要独立加载。独立缺口段只有一个点时使用 `PointMark`，避免 raw 回退数据存在而图表看似空白。
- 机器页、仪表盘的搜索使用稳定身份布局和页面焦点；统一 ⌘F 根据当前页面聚焦列表或终端，编辑器保留自身搜索，其他原生弹窗阻止穿透。终端的原生查找框在附着 key window 后处理一次焦点请求，重复 ⌘F 保留文字并重新获焦，重绘和后台窗口不抢焦点。快速连接辅助功能标签含主机名。
- SFTP 控制器仅在内存保存最近失败批次，保留最初目标目录，重试核对地址/端口/用户并使用最新配置及主机信任流程。重查目标和冲突，提供整批重传、忽略、取消及准确的传输/跳过数量；代次隔离拒绝迟到回调。16 项新增测试覆盖部分失败、路径及端点改变、冲突重查、取消/关闭、全跳过和目录读取竞态。
- 批量监控捕获点击时的 SSH 目标，一次保存、失败仅还原监控字段、成功一次调用现有调度协调器。7 项测试覆盖混合协议、保存失败、筛选后隐藏、取消当前采集和自动队列、保留手动刷新以及全局手动模式。窄窗口通过所选操作菜单访问，宽窗口显示适用 SSH 数量。
- 历史正确性测试覆盖同时间跨页、UUID 零值、raw/聚合回退、加权统计、重叠及裁剪缺口、固定读取上界、维护并发、取消/退出及旧结果隔离；另有浏览器键盘作用域和原生表格锚点回归。缺口比较按 UUID 归一化，只消除裁剪后同起点的次序差异，仍核对完整内容。
- 机器原生表格按四行/三行内容使用 74/66 pt 行高，与 SwiftUI 最小行高一致；SFTP 仍为 30 pt。缩放恢复按行身份执行，最多八次、按显示周期采样；预算耗尽释放旧恢复状态，辅助功能或键盘滚动不依赖滚轮通知即可更新锚点。

### 计算基准

Release、同进程旧算法对照、3 次预热与 30 次采样完成。10k/100k 样本各含 1,000 个缺口，测量的最大连续 MainActor 读取单元 P95 分别为 **428.591 → 9.709 ms（下降 97.73%）**、**4,215.658 → 11.949 ms（下降 99.72%）**；总查询 P95 分别下降 **9.16% / 15.06%**。此口径包含读取上界或一次分页及 DTO 累积，不是完整主线程轨迹、绘图或窗口响应耗时。原始数据、源码对应、内存范围和完整方法见 [MAC_PERFORMANCE_QA.md](MAC_PERFORMANCE_QA.md)。

### 真实窗口与辅助功能检查

以下尺寸为原生 QA 内容区预设，标题栏与工具栏另计。

- 在独立签名 `.macqa` 应用操作合成数据：机器和仪表盘覆盖 900×620、1440×900、1920×1080 的浅深色组合抽查。机器/仪表盘输入 `fixture`、光标左移后缩窄再输入 `X`，搜索保持焦点并得到 `fixturXe`；文字、插入位置和输入状态未因布局切换丢失。机器 11 项混合选择中仅操作 8 台 SSH，启用/暂停反馈数量正确，缩放保留选择。
- 实际终端执行 ⌘F、输入、再次 ⌘F 及缩放，辅助功能树确认 `terminal.display.search` 获焦且查询保留。编辑器 ⌘F 输入后显示匹配数；新建主机弹窗内执行 ⌘F 后继续输入，焦点和文字仍留在弹窗字段。该检查不宣称菜单项一定变为 disabled。
- SFTP 合成失败路由实际展示“部分项目可能已完成”及整批重传/忽略入口；重传再次进入注入的离线失败。窄窗和宽窗的失败信息与操作可见，没有执行真实远端上传或下载。历史路由在 900×620 深色显示 10k 样本的摘要、缺口以及 30 天 raw 回退产生的孤立点。
- 实际读取 AX 标签确认快速连接包含主机名；普通截图夹具覆盖布局矩阵。实际 VoiceOver 朗读未执行。XCUI 录屏确认搜索框处于拼音 marked text 状态并显示中文候选；测试随后改为用 Return 提交原始拉丁文字，再核对精确查询值，但该最终测试修订被下述 Runner 初始化失败阻断，未获得 runtime 通过结果。尚未完成跨缩放选择汉字候选、提交及继续编辑的完整验证，因此**中文 IME 组合输入未完整验收**，不以中文粘贴或稳定身份推断通过。
- 最终千台主机列表真实窗口复核：行点击、方向键可用，滚动 12 页后顶部为第 084 台；900×620 → 1440×900 → 900×620 → 1920×1080 深色 → 900×620 深色始终保留该主机及一项选择。部分可见行在恢复后对齐到完整行，保留的是行身份而非行内像素偏移。继续滚动三页后再扩窗，锚点跟随新位置，没有回到第 084 台。
- XCUI 的严格窗口边界断言发现添加服务器 sheet 底边超出最小父窗口，编辑器 scaffold 的首选内容高度由 560 调整为 520 pt，为 AppKit 原生标题和操作区留出空间；正文保留滚动，窗口边界断言不放宽。重启最终构建后，在 900×620 深色原生窗口再次打开 SSH 添加表单，标题、滚动正文、取消与保存操作完整可见；⌘F 后输入仍留在名称字段。该人工检查没有取得父窗口与 sheet 的精确 frame 比较，最终严格 XCUI 断言仍因初始化失败未执行。

原生表格的中间候选曾在点击 outline 容器后超时，采样显示主线程清理大量行约束，峰值物理占用 35.7 GB（`/tmp/serverdash-optimization-table-bounded-timeout.sample.txt`）；已停止隔离进程并废弃该候选。最终固定行高与有界恢复版本通过上述实际行操作及多尺寸往返，未复现该次卡住；本轮没有重复触发 outline 容器动作或进行长时内存压力测试，不据此宣称所有原生表格内存问题已排除。

### 验证边界

SFTP 重试和监控调度的新增测试主要使用注入执行器与受控 actor。真实远端断网后的三种冲突策略、指纹变更、凭据轮换、递归目录、大文件取消及真实采集进程退出没有本轮端到端矩阵；活动会话保留由现有生产路径及基础回归覆盖。历史测试使用内存 SwiftData 和合成数据，不等同磁盘大库、持续写入和多窗口长期压力测试。iPhone/iPad 验证为兼容构建，未在实体设备执行交互。

### 最终构建与回归

- 最终 macOS 全量普通 XCTest：**610 项，2 项跳过，0 失败**，测试用时 **264.846 秒**。两个跳过项为显式开启的大历史 Release 基准；其中本次查询基准已另行在 Release 执行并通过。原生终端 key-window 输入焦点测试本次实际执行通过。日志 `/tmp/serverdash-optimization-macos-verified-tests.log`；结果包 `.build/workspace-tests/Logs/Test/Test-ServerDash-2026.10.07_22-41-56-+0800.xcresult`。
- XCUI 本轮曾成功启动：初始 smoke **1 项通过**；第一轮 9 项 **1 通过、8 失败**，主要暴露测试中的重复 AX 按钮选择、原生 sheet/outlineRow 类型及夹具状态读取问题。修正后第二轮 9 项 **5 通过、4 失败**（168.083 秒）：刷新、历史图、SFTP 重传/忽略、SFTP 缩放保留选择及锚点、终端查找输入与重复 ⌘F 通过；剩余失败暴露拼音未提交的拉丁输入、非可点击的表格行选择及上述 sheet 边界。日志 `/tmp/serverdash-optimization-xcui-final.log`、`/tmp/serverdash-optimization-xcui-verified.log` 与同名 `.xcresult` 均保留，不将中途结果视为最终套件通过。
- 最终修订后的两次 9 项 XCUI 尝试均在启用 automation mode 时超时，**0 项执行、每次 1 个 Runner 初始化失败**，退出码均为 **65**，操作耗时 **75.394 / 73.309 秒**。日志 `/tmp/serverdash-optimization-xcui-complete.log`、`/tmp/serverdash-optimization-xcui-final-runtime.log` 与各自同名 `.xcresult` 保留。**最终 XCUI runtime 未通过**；根因未确诊，不写成已确认的隐私权限拒绝，也未绕过系统权限。普通 XCTest、签名检查与原生窗口人工操作分别记账。
- 最终应用、测试和签名 QA 的 `SWIFT_STRICT_CONCURRENCY=complete` 构建通过，第一方源码编译警告 **0**；依赖库已有并发警告未作为第一方结果隐藏或记为零。日志 `/tmp/serverdash-optimization-macos-final-build.log`、`/tmp/serverdash-optimization-qa-final-build.log`。QA App 和 Runner 的 `codesign --verify --deep --strict` 均通过。
- iOS Simulator（arm64/x86_64）和无签名 iOS Device（arm64）兼容构建通过：`/tmp/serverdash-optimization-ios-simulator-verified.log`、`/tmp/serverdash-optimization-ios-device-verified.log`。最终共享设计组件改动后已重新构建两种目标。移动端完整编译中原有 SwiftData/KeyPath 与 Citadel Sendable 警告保留；增量构建通过不代表这些原有警告消失。
- 全量测试重新生成 **132 张 PNG**，清单 `/tmp/serverdash-workbench-ui-qa/manifest.json`。这些为合成数据布局夹具；SceneStorage/原生合成层限制仍适用，不替代真实窗口交互或 IME/VoiceOver 检查。
- Apple-only tree 门禁 **17/17**、生成工程一致性及 RDP 缓存检查通过；版本仍为 **1.0.5（Build 10）**。日志 `/tmp/serverdash-optimization-generate-final-check.log`；`git diff --check` 通过。

## 2026-10-07 后续性能、状态反馈与传输修复

本轮继续基于上述未提交实现，版本仍为 **1.0.5（Build 10）**。

- 机器页复用已有筛选目录缓存，搜索、选择和窗口布局重新计算时不再重建分组计数与标签目录。新增回归覆盖查询改变时复用，以及机器成员、组层级和标签名称改变时失效。验证口径为构建次数和结果正确性，本轮没有新的窗口耗时或百分比提速结论。
- 历史摘要任务在启动扫描前核对取消与请求代次，立即关闭或替换请求时不再启动过时扫描。历史图保存其实际已加载条件：同主机切换指标或范围时保留旧图，并明确显示上次查询条件；加载失败后说明仍保留，重试成功后消失。换主机时清除原主机图表，避免旧图出现在另一台主机标题下。实时刷新继续保留原图并合并请求。
- 仪表盘卡片明确显示“自动监控已暂停”，已有快照时说明保留上次结果；手动刷新优先显示“正在刷新”。暂停状态仍保留最近采集失败原因，包括手动刷新或主机信任失败，完整说明可通过悬浮提示读取。原生卡片布局、手动刷新入口和调度规则保持一致。
- 修复 SFTP 下载批次的目标碰撞：例如本地已有 `report.txt`，下载 `report.txt` 与 `report 2.txt` 并选择重命名时，旧逻辑会将两项写入同一个 `report 2.txt`。现在先预留整批目标，重命名和跳过均考虑已经规划的项目，冲突预检复用相同规则；覆盖仍按用户选定的顺序执行。目标身份处理目录 symlink 别名及卷大小写，目录元数据按批次缓存，规划不写入占位文件。新增测试使用临时目录和注入执行器，没有连接远端。
- 上传与下载在打开原生选择面板前捕获服务器端点；上传同时捕获原目标目录。面板的事件循环期间若目录读取完成或主机配置改变，不会将已选的旧批次悄悄交给新的目录或端点。

本轮的 XCTest、构建及截图检查结果见下方最终记录。XCUI automation mode、完整中文 IME、VoiceOver 和真实远端验证仍保留上一轮所述边界，不将状态逻辑测试视作这些项目已通过。

- 首次 macOS 全量复跑 **626 项，2 项跳过，1 项失败**（272.492 秒），新增用例均通过；失败为终端夹具在查找框出现前的初始焦点断言。夹具原先仅等待父窗口成为 key，未等待 SwiftUI 原生终端附着，而生产 `focus()` 在终端尚无 window 时会直接返回。测试补上限时挂载屏障并保留原 firstResponder 恒等断言，失败诊断同时记录 key、marked text 和 modal 状态；本轮未改生产终端焦点代码。原日志 `/tmp/serverdash-followup-optimization-macos-tests.log`、结果包 `.build/workspace-tests/Logs/Test/Test-ServerDash-2026.10.07_23-12-45-+0800.xcresult` 保留，首次日志没有记录附着状态，故不将时序分析写成已确认的唯一根因。
- iOS Simulator（arm64/x86_64）和无签名 iOS Device（arm64）兼容构建通过，日志 `/tmp/serverdash-followup-optimization-ios-simulator.log`、`/tmp/serverdash-followup-optimization-ios-device.log`。后续仪表盘提示与 macOS 测试夹具修订不在移动端源清单中。没有执行实体 iPhone/iPad 交互。
- 最终 macOS 全量 XCTest **626 项，2 项跳过，0 失败**，测试用时 **265.201 秒**；跳过项仍为两个需显式开启的 Release 大历史基准。初始终端焦点、查找输入、重复查找、暂停监控后手动刷新错误提示及本轮新增的 **16 项**测试均通过。日志 `/tmp/serverdash-followup-optimization-macos-final-tests.log`；结果包 `.build/workspace-tests/Logs/Test/Test-ServerDash-2026.10.07_23-21-43-+0800.xcresult`。
- 最终 macOS 构建使用 `SWIFT_STRICT_CONCURRENCY=complete`，第一方 Swift 源码编译警告 **0**。Apple 主线范围检查通过（`/tmp/serverdash-followup-optimization-apple-scope.log`），`git diff --check` 通过。
- 最终全量测试重新生成 **132 张 PNG**（`/tmp/serverdash-workbench-ui-qa/manifest.json`）。实际抽查本轮 900×620 浅色与 1920×1080 深色仪表盘截图，暂停占位、保留结果和失败提示可见，卡片同行底部对齐；单行错误摘要截断时保留完整 help 文本。此处是布局截图检查，原生侧栏合成层留白与 SceneStorage 夹具限制仍适用；本轮未重跑 XCUI 或额外执行真实窗口键盘、IME、VoiceOver 操作。

## 2026-10-12 主机管理与批量操作打磨

基于现有未提交实现继续修改，版本保持 **1.0.5（Build 10）**，SwiftData V5、同步及凭据格式不变。历史查询、SFTP 整批重传和监控调度继续沿用此前实现；本轮不增加标签移除、批量重命名或批量刷新。

### 实现与正确性范围

- 整理面板持有打开时的目标 ID。预览和提交共用 `MachineBatchOrganizationPlan`，提交时重新解析全部目标；任何目标已删除或不再属于当前上下文时整批停止。目标校验先检查上下文及删除状态，再读取身份，覆盖数组仍保留已删除模型引用的情况。
- 分组及标签输入按批次规范化和匹配，保留既有大小写匹配、标签合并和排序。无有效变化不保存，重复添加已有标签保留原始 `tagsText`。应用前保存最新原始字段，先完成两类目录读取，再统一写入并保存一次。失败仅恢复本批字段和删除本批新建目录记录，无关编辑仍可随后保存；面板及输入保留。
- 整理、SSH 兼容导出、全协议导出与删除确认均固定目标。网格和列表右键已选主机作用于当前多选集合，右键未选主机仅作用于该台；宽工具区与窄菜单复用操作。启用和暂停分别显示实际会改变状态的 SSH 数量，零适用时禁用。结果使用可关闭提示区域；删除仍保留原凭据及连接清理流程。
- 摘要显示“显示 M/N 台 · 已选 K 台”，活动条件列出搜索、协议、分组、标签和监控，完整文本保留为提示。隐藏主机继续退出选择，清除筛选不改变排序。搜索控件身份和原生表格滚动桥未重建。
- `⌘N`、`⌘R`、`⌘⇧R` 与查找共用弹窗作用域判定，菜单可用性和实际执行各自检查；编辑器自身快捷键保留。普通 XCTest 覆盖全部 16 种窗口状态组合及执行前状态变化。
- 导入使用名称后缀游标及身份 UUID 索引，重复 UUID 保留首项。旧命名算法逐项对照覆盖编号空洞、大小写、显式编号名称与候选顺序；另覆盖身份缺失、凭据保存失败及清理失败。同步提交接口和凭据失败清理路径保持原有边界。

### 本轮真实窗口与辅助功能观察

使用单独构建并签名的 `ServerDashMacQA.app` 和离线合成数据，不连接真实主机。以下尺寸均来自原生 QA 内容区预设；标题栏另计。

- 实际检查 **900×620、1440×900、1920×1080 × 浅色/深色** 六种组合：窄窗网格、宽窗列表的数量、反馈、工具区及长主机名可见，无重叠。900 pt 窄窗的菜单包含整理、两种导出、监控启用/暂停和删除。
- 网格实际选中第 002、003 台：右键已选第 003 台显示作用数量 2，右键未选第 004 台显示数量 1，关闭菜单后原两项选择仍保留。空整理面板显示无变化并禁用应用；输入分组后预览 2 台，应用只移动这两台并反馈“已整理 2 台主机。”。网格切换列表及尺寸往返仍保留两项选择。
- 整理 sheet 内实际执行 `⌘N`、`⌘R`、`⌘⇧R` 后面板仍打开、输入和预览不变。此处输入中文使用粘贴，不能作为中文输入法组合输入证据。
- 弹窗打开时实际读取 File/View 菜单，确认“新建主机…”、“刷新全部服务器”、“仅重试失败的监控”均禁用；编辑器本地快捷键由既有回归继续覆盖，本轮没有再做编辑器真实窗口操作。
- 窄窗实际全选 11 台混合协议主机，菜单显示整理/配置包导出/删除 11 台、SSH 兼容导出 8 台、启用 8 台且暂停 0 台禁用。启用后反馈 8 台，菜单反转为启用 0 台禁用、暂停 8 台；暂停后仍选择 11 台。离线 QA 保持全局手动模式，不运行真实采集。
- 搜索输入 `fixture`、光标左移一位后从 1920×1080 缩为 900×620，再输入 `X`，得到 `fixturXe` 且搜索框仍获焦。无匹配筛选移除了原选择。尝试切换输入源并逐键输入 `zhong` 时只观察到普通拉丁文本，没有取得中文候选或 marked-text 状态，故**完整中文 IME 组合输入仍未验收**。
- 在 900×620 组合 SSH、验收分组、开发标签和已暂停监控条件，摘要及 AX help 含全部四项，匹配数量 1/11。清除筛选恢复 11/11，行顺序仍为此前选择的名称 Z–A；实际点击关闭按钮可移除操作提示。
- 以 1,000 SSH + 3 台其他协议夹具重开独立 QA，选择一行并滚动 12 页，顶部可见第 084 台。900×620 → 1440×900 → 1920×1080 → 900×620 深色后仍保留第 084 台及一项选择；恢复按行身份对齐，不承诺行内像素偏移。随后在列表选中第 084、085 台，右键第 085 台显示 2 台批量操作，右键未选第 086 台显示 1 台，原两项选择保留。

本轮实际辅助功能检查限于 AX 控件标签、状态、数量、help 文本及菜单禁用状态；**未运行 VoiceOver 朗读**。中文粘贴、普通键盘输入和 XCTest 不能替代完整 IME/VoiceOver 检查。没有操作实体 iPhone/iPad、真实远端或真实凭据。

计算基准、完整提交耗时及其范围另见 [MAC_PERFORMANCE_QA.md](MAC_PERFORMANCE_QA.md)。真实窗口操作、普通 XCTest、XCUI runtime 和实际辅助功能检查分别记录，不相互替代。

### 构建、普通 XCTest 与性能验收

- macOS 全量普通 XCTest **650 项、4 项跳过、0 失败**，测试方法合计 **269.512 秒**。日志 `/tmp/serverdash-host-management-full-tests.log`；结果包 `.build/workspace-tests/Logs/Test/Test-ServerDash-2026.10.12_11-32-45-+0800.xcresult`。四个默认跳过项为两个大历史基准和两个本轮主机管理基准；本轮主机基准已另行在 Release 执行。完整套件重新生成的布局截图仍有此前记录的 SceneStorage/原生合成层限制，不替代真实窗口。
- Release 1,000/10,000 条数据、同进程旧算法对照、3 次预热和 30 次采样：整理准备 P95 分别降低 **98.34% / 98.46%**，完整整理提交降低 **78.02% / 79.92%**；导入准备降低 **80.70% / 97.16%**，完整导入提交降低 **66.57% / 67.17%**。两项测试均通过，未出现完整提交退化。此处为纯计算及内存 SwiftData 提交，不含真实钥匙串、磁盘或窗口渲染；全部样本见 [性能验收记录](MAC_PERFORMANCE_QA.md#2026-10-12--host-organization-and-import-preparation)。
- iOS Simulator **arm64/x86_64** 和无签名 iOS Device **arm64** 的严格并发兼容构建通过，已检查二进制架构。日志 `/tmp/serverdash-host-management-ios-simulator.log`、`/tmp/serverdash-host-management-ios-device.log`。原有 SwiftData 宏生成 KeyPath、移动 Citadel 回调与依赖库的并发警告仍存在，本轮构建通过不表示移动端警告清零。未在实体 iPhone/iPad 执行交互。
- 生成工程与 `project.yml` 一致，RDP 缓存与开发检查通过（0 个开发检查告警），版本 **1.0.5（Build 10）**。日志 `/tmp/serverdash-host-management-generate-check.log`。
- 全量构建发现新增性能测试的三条闭包捕获隔离警告。随后将其 SwiftData 夹具、闭包及计时参数显式限定到 MainActor，并将无实例状态的辅助函数改为静态函数，避免捕获 XCTestCase 实例；生产代码、计时范围和样本不变。最终 Debug / Release `SWIFT_STRICT_CONCURRENCY=complete` 构建通过，第一方编译警告 **0**，仅有不依赖 AppIntents 的元数据提取工具提示。日志 `/tmp/serverdash-host-management-concurrency-verified-tests.log`、`/tmp/serverdash-host-management-release-concurrency-verified.log`；最终整理回归 **13 项、1 项默认跳过、0 失败**，用时 0.093 秒。此注解修订晚于性能采样，源码对应范围已在性能记录中说明。

### 本轮 XCUI runtime 与保留限制

- 本轮 Runner 能成功初始化。最终定向 XCUI **4 项、0 失败**，用时 **112.981 秒**，退出码 0：搜索焦点与缩放连续输入、整理面板预览及弹窗快捷键保护、网格勾选后切换列表并往返侧栏的选择保持、工作台原生快捷键及最小窗口新建表单边界。日志 `/tmp/serverdash-host-management-xcui-acceptance.log`；结果包 `/tmp/serverdash-host-management-xcui-acceptance.xcresult`。这是四项定向回归，不是整个 XCUI 套件通过。
- 搜索测试初次在仪表盘缩放后得到 `xture` 而非 `fixture`。测试现在在 Return 提交拉丁输入后明确用右方向键收拢选择，再缩放并继续输入，保留精确查询值断言；机器页和仪表盘均通过。没有因此替换生产搜索控件，也不将此结果记为完整中文候选输入通过。
- **XCUI 原生表格鼠标选行仍有未确诊差异。** 初始用例的 outlineRow 不可点击；改点地址、协议标记，以及显式激活应用/标题栏后，合成单击仍未产生选择。诊断确认目标坐标对应第 002 台的协议列，点击前后数量均为 0；这不是 Runner 初始化失败。日志 `/tmp/serverdash-host-management-xcui-selection-diagnostics.log`、`/tmp/serverdash-host-management-xcui-selection-active.log` 和同名结果包保留。
- 真实 CUA 坐标检查中，初始列表第一次协议列点击只让表格获焦，再次点击可选中该行；从网格切换列表后点击协议列也能选中。上述观察不足以确认 XCUI 差异的唯一根因。最终选择保持用例改为先通过网格复选框选择一台，再切换列表及往返侧栏，始终核对同一原生行的 `isSelected` 和“已选 1 台”。**这一通过结果覆盖选择保持，不替代原生表格鼠标选行路径的自动化验收**；该路径保留为限制，没有放宽选择断言或修改生产表格代码。
- 最终 QA 测试构建同样启用完整并发检查，没有第一方编译警告。源码及文档 `git diff --check` 通过。中文 IME、VoiceOver、实体移动设备与真实远端的未执行范围仍以上文记录为准。

## 手动运行完整 Mac UI 测试

在 GitHub Actions 的 **macOS → Run workflow** 选择待验收分支，勾选 **Run the full signed ServerDashMacQA UI suite**。也可在仓库中执行 `gh workflow run macos.yml --ref '验收分支名' -f 'run_mac_ui=true'`。默认关闭，推送和拉取请求不会运行这一步。

在 **Strict build and tests → Run signed Mac UI tests** 确认该步骤执行成功。它在同一台临时托管 Mac 上配置屏幕，用独立的 DerivedData 构建并验证 ad-hoc 签名，串行执行整个 `ServerDashMacQA` 方案。结果必须与测试源码中的方法一一对应，1.0.9 的 40 项和本版所有新增方法均须通过，不能重复、遗漏或跳过。日志只报告阶段、屏幕尺寸、退出码、测试计数和源码内的失败方法名，不上传 UI 原始日志、截图或结果包。

### 1.0.10 候选版范围重试明细

在独立的 `ServerDashMacQA` 方案中运行完整 `ServerDashMacQAUITests`。以下场景使用 `--fixture-page dashboard --fixture-attention <场景> -ApplePersistenceIgnoreState YES --fixture-monitoring-trace`，将 `<场景>` 替换为表中名称。采集由离线夹具控制，真实调度、点击、窗口和滚动仍由应用执行。

| `--fixture-attention` | 操作和检查 |
| --- | --- |
| `held` | 搜索 `alpha`，选择“需要处理”，重试当前范围，在等待期间改搜 `beta`。加上 `--fixture-finish-on-sheet`，从“重试中”打开明细，确认窗口内结果自动更新。未加此参数时从“监控采集”菜单完成采集。核对 2 成功、0 未成功、2 跳过，关闭摘要后从“更多刷新选项”重开，再从详情和历史返回。核对原四行、顺序、指纹及认证原因，确认没有额外采集。 |
| `privacy` | 使用 900 × 620 深色窗口。查看后隐藏地址、更换第二台目标并重开。核对可见文案与辅助功能树均未泄露地址和原始诊断，更换后的行没有可操作入口。 |
| `five` | 使用宽窗，先让一台需处理主机保持忙碌，另一台正在排队时由独立检查提交有效样本。逐台核对成功、失败、忙碌、指纹保护和其他检查恢复，共 1 成功、1 未成功、3 跳过。 |
| `scale` | 使用 `--fixture-width 1440 --fixture-height 900 --fixture-theme light`。按名称排列的 1,000 台主机中，第 1 台首次超时，第 2 至 400 台需核对指纹，余下 600 台待检测。点击范围重试，等待 1 成功、0 未成功、399 跳过，然后打开明细并滚动。 |

范围重试按钮为 `dashboard.attention.retry`，摘要为 `dashboard.attention.result`。明细标识使用 `dashboard.retry.details.` 前缀。入口为 `open`，面板为 `sheet`，滚动区为 `list`，序号为 `ordinal.1` 至 `ordinal.400`，行和详情按钮分别为 `row.<UUID>`、`detail.<UUID>`。千台夹具首末行 UUID 末段分别为 `000000000001` 和 `000000000400`，共同前缀为 `00000000-0000-4000-8000-`。用 `close` 或 Esc 关闭，在 `dashboard.refresh.options` 中选择 `reopen`。

`testDashboardRetryDetailsMeasureThousandHostOpenAndScroll` 分开测量从首次点击明细到首行按钮可操作的时间，以及从滚轮事件到新的行号完整可见的时间。核对 `SD110_RETRY_UI` 数值和本次结果包中的打开与滚动截图。耗时包含 XCTest 和辅助功能查询往返。目录、查询、缓存及状态更新的四项性能基准另外比较。

### 1.0.9 候选版仪表盘验收要点

仅在隔离的 `ServerDashMacQA` 中配合 `--fixture-page dashboard` 使用以下场景。夹具向监控调度器提供样例采集结果或可控时间，筛选、计数、按钮和重试仍由应用代码处理。以下是待核对的行为。

| 参数 | 核对内容 |
| --- | --- |
| `--fixture-attention mixed` | 分组含子组、标签和搜索取交集。切换“已暂停”和“需要处理”，核对空结果、离线提示、凭据及指纹入口、旧菜单和历史。打开详情不触发监控采集，点击刷新后才有单台采集请求。 |
| `--fixture-attention held` | 发起重试后保留旧值和原因。处理中切换筛选，检查请求集合固定，同一台主机只提交一次。 |
| `--fixture-attention time` | 用可控时钟推进至第 59 和第 60 秒，覆盖尚无样本、已有样本、手动模式、恢复自动监控以及离线与睡眠重叠的情况。 |

检查 900 × 620 和较大窗口的浅色与深色布局。通过控件的辅助功能标识和标签核对重试、凭据检查、可信主机、详情与历史入口。使用 `--fixture-monitoring-trace` 查看各样例主机的实际采集次数。时间场景还会报告已完成的时钟判断和工具栏显示的计数，两者都应与当前时间点相符。界面夹具不执行 SSH 授权，后台信任写入保护由 `MonitoringNoninteractiveTrustTests` 使用独立文件和写入记录器核对。完整 VoiceOver 操作仍需独立人工检查。
