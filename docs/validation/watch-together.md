# 一起看跨端验证

BiliSail 的 PC、手机和 Android TV 共用 Bili-SyncPlay 房间和播放控制逻辑。每台设备填写同一个服务器地址，用「房间码:加入令牌」邀请其他成员。自建服务在 `ALLOWED_ORIGINS` 加入 `https://bilisail.invalid`。与原生 BiliPai 联调时，也保留 `https://bilipai.invalid`。与浏览器扩展联调时，保留扩展自己的来源。非本机连接使用 `wss://`。参见 [Bili-SyncPlay 协议 v6](https://github.com/sky1wu/Bili-SyncPlay/blob/main/docs/reference/protocol.zh-CN.md)。

| 端 | 入口 |
| --- | --- |
| PC | 播放器顶栏「一起看」，或首页头像「我的账号 → 一起看」。窄窗口从「更多播放选项」进入。共享视频通过当前播放工作区打开 |
| 手机 | 竖屏从「更多播放选项」进入，横屏可以使用播放器顶栏；首页头像「我的账号 → 一起看」也可直接建房或入房 |
| Android TV | 播放器「更多」→「一起看」，使用方向键、确认键和电视文本编辑器操作 |

普通 BV 视频、分 P 和明确的番剧单集链接 `/bangumi/play/ep…` 可共享。加入已有房间后，播放器对齐共享视频、播放状态、位置和倍速。播放控制沿用房间原始共享地址，兼容浏览器和 BiliPai 使用的分 P 或 CID 表示。切换播放页时按服务端提供的快照年龄和本机单调时钟补算位置。房间只接收前台播放页的操作，已选择的共享视频不会在用户浏览其他标签时反复弹回。直播、课程、离线下载和远端投屏没有同步入口。

## 验证记录（2026-12-20）

- 静态分析通过。同步观看专项共通过 131 项测试，涵盖房间协议、页面交接、播放器、对话框、PC 宽窄窗口、手机横竖屏和 TV 遥控菜单，以及重复接收当前视频分 P 或番剧单集的路由。
- BiliSail `0fc06dc3` 的 Flutter 全量测试通过 7,128 项，跳过 7 项。
- Linux x86_64 Debug 包已构建成功，产物为 `build/linux/x64/debug/bundle/bilisail`。本机缺少 Vulkan 头文件，重试时使用解包到验证缓存的 Arch `vulkan-headers`。构建进程组上限 4 GiB，原生构建使用两个并行任务。
- Linux 桌面通过播放器顶栏入房并分享真实视频。对端下发暂停、跳到 00:45 和 1.5 倍速，桌面播放器到达目标状态。桌面发出的播放、暂停、进度跳转和 1.25 倍速也被对端收到。验证使用独立的 Xvfb、D-Bus 和测试配置。无 Secret Service 的会话启动时发生 `LibsecretError`，为该会话启动临时 GNOME Keyring 后正常运行。
- Linux 在 Xvfb 下跟随共享视频时发生过 `SIGSEGV`，退出播放页后再手动打开另一条视频也复现。GDB 将崩溃定位到 mpv 内置的 `lua/stats` 脚本线程。针对 Linux 随包构建的 libmpv 禁用 Lua 后，重建产物已确认没有 Lua 动态库依赖。复测时，桌面端手动打开两条视频均能播放，随后入房并跟随对端切换到第三条。新播放器停在 00:32、1.25 倍速，并向对端发送了新视频上的播放和暂停操作。
- 本地运行实际 Bili-SyncPlay 上游服务，三个客户端使用 BiliSail 的 Dart WebSocket 实现验证邀请码加入、共享第二分 P、对端暂停与跳转、倍速更新，以及跟随共享番剧单集。
- 手机端用 `0fc06dc3` 的 Android arm64 Release 包在 API 36 模拟器上实测。从真实 B 站视频进入「一起看」，用邀请码入房并同步当前视频。对端下发暂停、跳到 01:12 和 1.5 倍速，播放器及 Android MediaSession 均反映了目标状态。手机端随后点击播放和暂停，对端收到两条用户操作、播放期间的进度心跳和退出事件。
- x86_64 Debug APK 已通过 Android 原生库检查，并在 API 36 Android TV 模拟器确认可以打开真实 B 站视频。随后在同一模拟器安装 `0fc06dc3` 的 x86_64 Release 包。通过方向键进入「更多播放选项 → 一起看」，用电视文本编辑器保存服务器地址和邀请码并成功入房。电视分享当前视频后，对端下发暂停、跳到 01:00 和 1.25 倍速，界面和 Android MediaSession 均到达目标状态。随后遥控器触发播放、暂停，对端依次收到两条用户操作。
- Debug 构建和模拟器分开运行。构建进程组上限 4 GiB，Gradle 堆上限 1 GiB，单 worker。Debug 包复用了本机旧版开发包内哈希一致的 x86_64 MPV 库，并通过 APK 检查。手机和 TV 模拟器串行运行，宿主进程组上限分别约为 3.6 GiB 和 3.75 GiB。
- 三端均使用 `ws://127.0.0.1:8787` 连接本机 Bili-SyncPlay 1.3.7，手机和 TV 经 `adb reverse tcp:8787 tcp:8787` 转发。对端使用独立协议测试客户端。脱敏后的事件记录位于 `~/.cache/bilisail-sync-verification/`，文件名为 `phone-summary.jsonl`、`tv-summary.jsonl`、`desktop-summary.jsonl` 和 `desktop-retest-summary.jsonl`。

- 2026-12-20 首页头像「我的账号」新增「一起看」入口，无需先进入播放页即可建房或入房；没有播放页时点击「打开共享视频」通过工作区导航打开，进入播放页后继续同步。账号菜单、一起看控制器、房间弹窗和账号工作区定向测试共 140 项通过，静态分析无问题。

## 待验证

- 通过部署后的 `wss://` 服务，让 PC、手机和实体 TV 在同一房间中同时播放。Windows、macOS 和 ARM 实体电视的应用验收，以及浏览器扩展和原生 BiliPai 作为真实对端的联调仍待完成。
- 2026-12-20 实测，向 `wss://sync.skyarkplay.com/` 发送携带 BiliSail Origin `https://bilisail.invalid` 的 WebSocket 握手，服务端返回 HTTP 403。当前一起看功能需使用允许此 Origin 的服务。上游扩展的发布构建支持内置公共服务器地址，公共服务需要由维护者放行 BiliSail 后才能作为客户端的可用默认地址。见 [上游部署指南](https://github.com/sky1wu/Bili-SyncPlay/blob/main/docs/operations/deployment.zh-CN.md)。

## 分支与构建

- 一起看改动已合并到 `master`，不再使用 Alpha 分支；`alpha/watch-together-1.3.4-1` 已删除。见 [GitHub Actions](https://github.com/mudern/BiliSail/actions)。
- 仓库 GitHub Actions 已重新启用。`CI` 工作流支持手动触发 Android、Windows、macOS、iOS 和 Linux 全部平台构建，`Release preview` 按目标复用已完成构建并汇总预发布草稿；`Android development APK` 流程用于 arm64、ARMv7 和 x64 测试包。
- 该 fork 尚无正式 Android 签名配置。此前本地验证记录保留：[本地构建草稿](https://github.com/mudern/BiliSail/releases/tag/untagged-915ff16eee03968c873f)包含 Android ARM64、Android x64 和 Linux x64 三个包；Linux Release 归档在 Arch Linux 上以 4 GiB 进程组上限构建，完成了启动及视频输出检查，供兼容系统使用。Android 测试 APK 来自 `0fc06dc3`。
