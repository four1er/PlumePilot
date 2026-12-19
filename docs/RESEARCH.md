# Skydive 低延迟研究与证据

[回到架构说明](../ARCHITECTURE.md)　·　[核心架构回归自检](../Sources/PlumeChecks/main.swift)　·　资料快照 2026-12-18 UTC

## 结论与证据强度

**最值得复现的特性是让系统始终准备好处理下一条信息。** 用户说话时可以建立连接和理解屏幕，执行动作时继续观察，目标确定后本地核验。官方资料明确支持并行观察与执行。本机还能看到预热、按节奏送帧、命令时间戳和冲突检查。拿这些线索复原客户端的职责划分有依据，拿它们推算推理服务每步耗时则没有依据。

文中“官方”指公开发布与开发者文档。“本机”指指定签名版本的静态信息。“推断”是可被后续实验推翻的工程判断。开源项目的样本均来自固定提交，未运行其安装器或应用。

## 一、OpenAI 公开了哪些关键机制

| 问题 | 直接证据 | 对设计的意义 |
|---|---|---|
| 基准是什么 | [Meet Skydive](https://openai.com/index/meet-skydive/) 比较同一个 GPT‑6.1 Terra。对照是原 ChatGPT Computer Use 的 Fast 档。新信息出现到点击的速度，Default 为 17×，Fastest 为 26×。OSWorld 2.1 每任务约 11 分钟降至 2 分钟，准确率接近 | 不能把倍率换算为语音首响应或绝对毫秒数。公告未给相同口径的完整原始样本和端到端 p95 |
| 哪些等待被消除 | [发布文的技术部分](https://openai.com/index/meet-skydive/#how-we-built-this) 说明桌面视频持续进入模型，执行期间仍可观察，语音以音频 token 流输入。模型侧推理栈与连接软件都做过重建 | 针对每轮显式要截图、等截图、等上一动作全部结束的串行依赖。视频协议单项贡献未知 |
| 用户如何改口 | [官方操作说明](https://learn.chatgpt.com/docs/features/skydive) 说明未说完即可行动。[帮助中心](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) 提醒真实键鼠活动能暂停部分动作，停手后助手可能恢复 | 人工接管、停止和真正独立的鼠标需要分别设计与验证 |
| 安全检查是否被跳过 | [Terra 系统卡 Skydive 附录](https://deploymentsafety.openai.com/gpt-6-1-terra/skydive) 描述快速初筛，将可疑内容或操作交给第二级推理，检查能同步干预动作 | 可借鉴分级和提交前阻断。我们的规则引擎无法直接等同官方训练出的监控器 |
| 模型本身提供什么 | [Terra 发布文](https://openai.com/index/introducing-gpt-6-1-terra/) 和 [API 模型页](https://developers.openai.com/api/docs/models/gpt-6.1-terra) 支持视觉定位、图像输入及 computer use，公开模态表列明不支持原生音频、视频输入 | 可以选相同名称的模型做对照，不能据此声称复现了 Skydive 的模型输入管线 |

### 邻近技术也有公开材料，证据范围限于 GPT‑Live 与 Realtime

[OpenAI 的语音基础设施文章](https://openai.com/index/delivering-low-latency-voice-ai-at-scale/)说明媒体往返、抖动、丢包、就近接入和会话归属都影响响应。[GPT‑Live 工程复盘](https://openai.com/index/continuous-voice-interaction-with-gpt-live/)更直接地说明了三件事。

1. 媒体流与业务逻辑分开。工具阻塞不能拖停音频。持续推理服务还需要管理每个会话的状态和上下文压缩。客户端只靠选一种语言或视频编码，不能接管这些服务端工作。
2. 完整的 WARP 方案把媒体与数据握手从 6 个网络往返减到 1 个。以 60 ms RTT 为算例，若握手完全串行，差额约 300 ms。这个量仅属于建连，不能按点击次数重复累加。
3. Instant Connect 把 SDP 信令提前协商。公开的 [GPT‑Live WebRTC 指南](https://developers.openai.com/api/docs/guides/voice-webrtc?api=live#use-instant-connect)允许先准备连接票据，用户开始对话后才激活。仅准备或刷新票据不计语音时长，[计费文档](https://developers.openai.com/api/docs/guides/voice-latency-cost?api=live)另列实际启动费用。建议在选择 Live 模式后预备，不在后台常开麦克风。

[公开 WARP 指南](https://developers.openai.com/api/docs/guides/realtime-webrtc-warp)覆盖 GPT‑Live 和 Realtime，包含 DTLS 1.3、SPED、SNAP、预协商数据通道。相关提案和客户端支持仍在变化。需要先核验选定的原生 WebRTC 构建，允许只开部分能力和标准连接回退。本机的预约与回退线索和这个方向相符，**没有证据证明该版本 Skydive 默认启用了完整 WARP 或复用了同一票据服务**。

## 二、本机签名应用的静态剖面

检查对象为 ChatGPT 安装包内的 `Contents/Resources/Skydive.app`，避开了其他同名开源应用。主程序为 arm64，最低系统版本为 macOS 26.0，版本 `26.1216.1002597`，构建号 `1002597`，标识 `com.openai.sky.dive`。签名主体为 OpenAI OpCo, LLC，严格签名检查通过。主程序 SHA‑256 为 `9eb7c15116abf39181d0f19bf3a03eaaffb8d07744131abb911f237dace8479d`。

只查应用包元数据、LaunchAgent 描述、签名、动态依赖、导入表、可见字符串和 Swift 反射字段。用字段归属区分真正的数据结构与孤立字符串。没有启动或注入应用，没有读取会话、凭据或用户画面，没有拦截网络流量。以下是摘要，不分发官方二进制、资源或内部协议实现。

| 层次 | 本机可复核线索 | 合理推断与边界 |
|---|---|---|
| 宿主与生命周期 | Info.plist 有后台启动、返回宿主、设置助手能力。内嵌 SkydiveHelper，LaunchAgent 有 Mach 服务，助手导入 NSXPCListener | 主体可独立运行，有辅助进程。不能断言每个命令经过 XPC，或助手拥有全部输入权限 |
| 采集 | SCStream、SCContentFilter、SCStreamFrameInfoDisplayTime、CVPixelBufferPool、IOSurface、Metal。DesktopVideo 有 latest、latestAcceptedAt、latestPixelView、inputRevision | 流式捕获、画面与时间关联、缓存最新可用视图。无法据此确认零拷贝、采集频率或队列上限 |
| 送帧节奏与预热 | ModelVideoCadence 有 interval、earlyAllowance、nextTime。PictureMode 可见 warmupIdle、warmupRequested、warmupEncoding、warmupSent、live。另有 forceNextFrame、PreparedScreenEncoder | 强烈支持编码预热和独立送帧节奏的设计。不能推断所有帧都被模型看到 |
| 编码 | LiveKitWebRTC.framework、LKRTCVideoEncoderH264、ExternalScreenEncoder、ExternalScreenFrame 的 pixels、forceKeyFrame、displayGeneration。导入 VT 的实时、低延迟码控、硬编、帧重排属性 | H.264 和定制编码链路线索很强。也有录制及其他编码路径，某个常量存在无法确定取值或当前使用的编解码器 |
| 音视频与控制 | LocalPeer 反射字段包括 audioSender、videoSender、capturer、peerConnection、dataChannel。DirectAudioDevice 有输入延迟、待处理音频帧与设备生命周期字段 | 与音视频轨和控制事件分离吻合。LiveKit 的 WebRTC 框架不能证明使用 LiveKit 云、SFU 或某种服务端拓扑 |
| 冷启动 | WebRTCReservation 有 slot、preparing。可见预约通道未打开后尝试普通协商的提示、准备 H.264 的标识和开始采集并连接的描述 | 有提前准备与回退路径的证据。尚无线上启用率、握手耗时或节省时间实测 |
| 状态与旧动作 | SkydiveFrameSubmissionFence 有 generation，另有 steeringRevision、taskRevision、stateEpoch、captureAfter 和过期输入跳过提示。DesktopInput.InputGuard 有 capturedAt、requireFreshPicture、isUninterrupted | 支持给动作绑定观察和任务版本、冲突后要求新画面。未确认真实过期判定逻辑 |
| 人机输入 | VirtualInputRouter.Route 可见 desktop、window、composerPointer、nativeMenu 等类别。PhysicalInputMonitor、ClickPacing、AXUIElementPerformAction、CGEventPostToPid、CGEventPost、CGWarpMouseCursorPosition 均存在 | 有多条输入与路由路径。无法证明所有操作都保持真实鼠标独立，也不能断言一定调用某条路径 |
| 风险与回执 | GuardianWait 可见 client_wait_ms，CommandTiming 同时记录命令、画面时间及三段时长。另有用户改口、停止、已完成动作数的指标 | 延迟评测应把审核、排队、执行和效果分别计时。未获得任何运行期遥测样本 |

### 最有价值的是计时字段

| 看什么 | 本机静态字段示例 | 我们如何检验 |
|---|---|---|
| 建连 | `offer_to_data_channel_open_ms`、`data_channel_open_to_session_created_ms`、`ready_at_submit` | 连接打开、服务就绪、提交时是否已热分别记 |
| 首个动作 | `submit_to_first_action_ms`、`speech_to_first_action_ms`、`first_frame_preparation_ms` | 记录文字提交、语音开始、语音结束和首个有效输入。官方 speech 起点定义未知 |
| 画面到决策 | `input_video_capture_ntp_ms`、`capture_to_first_accepted_token_ms`、`capture_to_ready_ms` | 关联输入帧与首个完整可执行提议。客户端收到第一个 token 的时刻不能代替决策完成 |
| 排队和执行 | `ready_to_start_ms`、`execution_ms`、`client_wait_ms` | 观察排队、确认与 OS 提交，另测后续 UI 变化 |
| 服务诊断 | `network_round_trip_ms_sum`、`extra_accepted_token_count`、`speculation_step_count` | 值得关注 RTT 和推理优化。字段名不足以证明使用了某种推测解码算法，更不能推出模型规模、缓存策略或吞吐 |

## 三、公开可选的模型路径

| 路径 | 能直接使用什么 | 在桌面操作中的限制 |
|---|---|---|
| [Responses WebSocket](https://developers.openai.com/api/docs/guides/websocket-mode) 加 [Computer use](https://developers.openai.com/api/docs/guides/tools-computer-use) | 持久连接、`generate: false` 预热、`previous_response_id` 续接、短动作批次。可选择自定义工具 | [原生工具批次](https://developers.openai.com/api/docs/guides/tools-computer-use-integration)完成后要回传截图。单张图与持续视频有不同的时序。断线后模型上下文与桌面状态需要分别恢复 |
| [GPT‑Realtime‑2.1](https://developers.openai.com/api/docs/models/gpt-realtime-2.1) | 音频、图像输入及函数调用。适合一次语音会话内按事件插入所需图像 | 模型页列明不支持原生视频。需要自己绑定画面、意图及函数调用，处理打断 |
| [GPT‑Live‑1.2](https://openai.com/index/introducing-gpt-live-1-2/) | 音频和视频走同一 WebRTC 连接，可持续听、看、说。适合边说边指导、随时改口 | [视频指南](https://developers.openai.com/api/docs/guides/voice-webrtc?api=live#share-video)说明会采样缩放。[委派指南](https://developers.openai.com/api/docs/guides/live-delegation#add-images-and-visual-context)说明两种委派均不接收连续轨。托管 Responses 每次委派最多可自动接收 8 张采样帧，客户端委派需要自行传图 |
| [Gemini Live](https://aistudio.google.com/docs/live-api/capabilities#sending-video) | 流式音频、离散图像与[函数调用](https://aistudio.google.com/docs/live-api/tools)。适合作为另一家供应商的对照 | 所查 Live 指南给出逐图视频最多 1 帧/秒。客户端仍应高频观察和复核。不同模型、传输和工具结果附件能力需分别声明 |
| 本地规则、AX、OCR、可选本地视觉模型 | 可在本机完成即时停止、明确快捷指令、控件查找和后验检查 | 不保证跨应用长程推理质量。必须同时测识别错误、冷加载、能耗和内存 |

最适合拿来验证架构的分界是“需要新视觉事实吗”。若不需要，精确执行本地意图。若画面能由结构化状态充分表达，优先传控件摘要。若需要图像，再上传限定范围的画面。连续外发视频应由交互收益和用户选择共同决定。

## 四、GitHub 同类项目排名与源码核查

**范围**　按“项目明确提及 Skydive，且其自身提供可用自然语言感知并操作本地桌面的开源应用”筛选，跨操作系统。2026-12-18 18:29:55 UTC 通过 GitHub REST 搜索取得同一份排名快照。查询为 [skydive in:name,description,topics,readme stars:>500 fork:false archived:false](https://github.com/search?q=skydive+in%3Aname%2Cdescription%2Ctopics%2Creadme+stars%3A%3E500+fork%3Afalse+archived%3Afalse&type=repositories&s=stars&o=desc)，按 stars 降序，单页 100，共 28 条，未标记结果不完整。第五名超过 500，故此查询内的星数下限不影响前五。链接显示实时排名，表内为快照。

排除导航目录、网络分析器、模型权重、只把任务交给官方应用的插件，以及只在 README 里宣传其他仓库的项目。例如 [dsh-purge](https://github.com/kingcharleslzy-ai/dsh-purge) 链接到独立的 [Deepfall](https://github.com/kingcharleslzy-ai/deepfall)，前者的星数没有移给后者。该口径不代表整个 GUI Agent 生态的绝对排名。按仓库计数会包含同源实现，Star 是仓库累计值，不能代表当前版本的独立验证或采用率。

| 排名 | 仓库 | Star | 审阅快照 | 根目录许可标识 | 关键设计 |
|---:|---|---:|---|---|---|
| 1 | [walidboulanouar/freefall](https://github.com/walidboulanouar/freefall) | 29,898 | [67d3757](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/LICENSE) | MIT | 原生采集执行、Python 会话、预热、即时命令 |
| 2 | [saadkamal/opensky](https://github.com/saadkamal/opensky) | 5,550 | [4c1b65e](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/LICENSE) | MIT | Electron、本地停顿识别、流式语音与按需截图 |
| 3 | [Anil-matcha/open-skydive](https://github.com/Anil-matcha/open-skydive) | 4,097 | [fcdd8cf](https://github.com/Anil-matcha/open-skydive/blob/fcdd8cf1420445654f815dd14036e631b7596b92/LICENSE) | MIT | Freefall 衍生、流式分发与审核重叠 |
| 4 | [lymvista/DeskDive](https://github.com/lymvista/DeskDive) | 3,097 | [4cff136](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/Cargo.toml#L1-L9) | MIT OR Apache-2.0 | Rust、统一控制、画面与指令版本校验 |
| 5 | [codeWithNitish01/OpenUltron](https://github.com/codeWithNitish01/OpenUltron) | 1,470 | [997ff41](https://github.com/codeWithNitish01/OpenUltron/blob/997ff412572217bbee62c4a698f50a8ea821abe8/LICENSE) | Apache-2.0 | Windows UI Automation 控件编号与视觉回退 |
| 补充 | [milind-soni/tiptour-macos](https://github.com/milind-soni/tiptour-macos) | 775 | [f2740fc](https://github.com/milind-soni/tiptour-macos/blob/f2740fc0f54dc5eabd231b0975aa934faad216a9/LICENSE) | MIT 文件，保留上游声明 | macOS 原生语音与按需图片，Rust 动作驱动 |

源码均取自表内 Git 提交。查看根许可仅用于辨别项目关系，不覆盖所有依赖和模型。以下每个技术判断都可沿链接定位到相应实现。

### 1　Freefall 适合研究完整会话和输入边界

macOS 客户端用 [ScreenCaptureKit](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/Capture.swift#L520-L546) 取显示时间，另有[亮度差分、遮罩与 JPEG](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/Capture.swift#L585-L644)。[本地 WebSocket](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/BrainConnection.swift#L1-L11) 承载 JSON 和媒体。[Python 会话](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/session.py#L509-L522)在说话期间预热选定规划器，[即时路径](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/session.py#L1096-L1130)可跳过模型。[规划循环](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/brain/loop.py#L1-L8)边解析完整命令边排队，单一分发器串行执行。

[执行器](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/Executor.swift#L50-L77)区分后台 AX、按进程发事件和全局驱动，[底层投递](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/EventPoster.swift#L52-L84)显式区分进程与系统事件。值得保留这种边界。我们的第一版只保留不移动真实指针的路径，目标窗口不确定就停止。将媒体热路径放在宿主内，减少序列化和跨进程所有权问题。是否引入独立模型进程用故障隔离和实测开销决定。

### 2　Opensky 适合研究语音终点与首动作

[语音模块](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/app/speech.js#L30-L50)按 20 ms 块计时，启用识别的短命令路径用 13 块静音约 260 ms。[提前转写](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/app/speech.js#L158-L195)在静音尚未走完时开始。只有识别出的完整指令才走[本地快捷操作](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/app/commands.js#L160-L188)。[Gemini 路径](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/app/gemini.js#L41-L101)跳过相同背景帧，用单次在途采集避免把动作前的图配给动作后的回执。[Realtime 路径](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/app/realtime.js#L208-L236)则在说话中准备预览。

可借鉴的是把识别时间藏进用户自然停顿，并且在操作后主动取证。不要把固定静音阈值照搬到中文长句，尤其要覆盖“先别点”“换一个”和中英混说。

### 3　Open Skydive 适合研究如何重叠审核

[许可](https://github.com/Anil-matcha/open-skydive/blob/fcdd8cf1420445654f815dd14036e631b7596b92/LICENSE#L1-L5)明确注明源自 Freefall。它与第一名分别占排行榜位置，架构证据只算一个家族。[规划循环](https://github.com/Anil-matcha/open-skydive/blob/fcdd8cf1420445654f815dd14036e631b7596b92/src/openskydive/brain/loop.py#L785-L859)收到完整命令即可开启异步风险评估，等候前一个动作时已在做准备。[真正执行前](https://github.com/Anil-matcha/open-skydive/blob/fcdd8cf1420445654f815dd14036e631b7596b92/src/openskydive/brain/loop.py#L475-L540)仍会等待最终判定。[新帧条件](https://github.com/Anil-matcha/open-skydive/blob/fcdd8cf1420445654f815dd14036e631b7596b92/src/openskydive/server/session.py#L738-L753)避免直接沿用旧图。

值得保留提前准备、按顺序提交的原则。该处命令队列未显式指定容量。我们的每批提议有上限，后续动作的目标和授权在执行前重新核对，避免把针对旧状态的审核结果当作永久许可。

### 4　DeskDive 适合研究并发与取消

[会话控制层](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/src/control/mod.rs#L1-L44)归并模型、HUD 与 MCP 请求。[接收检查](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/src/control/owner.rs#L655-L686)核对会话、代际、场景版本和观察编号。[实时适配器](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/src/models/brain/gemini_live.rs#L99-L167)处理取消与待发帧的次序，[缓存最新观察](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/src/models/brain/gemini_live.rs#L280-L340)。[macOS 坐标处理](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/src/desktop/macos/screen.rs#L1-L58)分别维护像素与系统点数，并考虑混合缩放。

优先借鉴控制器对过期结果的拒绝规则。媒体拥堵时只保留最新待处理画面，键鼠释放、取消与确认不能一起被覆盖。[项目性能表](https://github.com/lymvista/DeskDive/blob/4cff13664fd46baa64ab74f3576700c4dee70ab7/README.md#L231-L239)的 5.74 ms 是 Linux X11 1080p 采集 p50，样本 20 次。它不能代表 macOS、视觉推理或语音到动作的速度。

### 5　OpenUltron 适合研究控件编号

[Windows Pilot](https://github.com/codeWithNitish01/OpenUltron/blob/997ff412572217bbee62c4a698f50a8ea821abe8/src/ultron/server/pilot_mode.py#L334-L415)有单任务锁，对明确的启动指令直接执行，对其他任务把窗口控件交给模型并逐行处理命令。[控件复核](https://github.com/codeWithNitish01/OpenUltron/blob/997ff412572217bbee62c4a698f50a8ea821abe8/src/ultron/server/desktop_control.py#L660-L691)再次读取名称、类型和位置，超出坐标容差就拒绝旧编号。[视觉定位](https://github.com/codeWithNitish01/OpenUltron/blob/997ff412572217bbee62c4a698f50a8ea821abe8/src/ultron/server/desktop_control.py#L693-L747)可对缺少语义的目标使用带编号图片。

在 macOS 可用 AX 实现类似的短期控件引用。编号只对当时窗口和观察有效。同名按钮不能只看文字。不要直接移植 Windows 的位置容差、全局鼠标移动或前台焦点假设。

### macOS 补充样本　TipTour

[LiveVoiceSession](https://github.com/milind-soni/tiptour-macos/blob/f2740fc0f54dc5eabd231b0975aa934faad216a9/TipTour/Voice/LiveVoiceSession.swift#L95-L130)有 3 秒周期截图和按屏幕记录的感知哈希，[明确手势](https://github.com/milind-soni/tiptour-macos/blob/f2740fc0f54dc5eabd231b0975aa934faad216a9/TipTour/Voice/LiveVoiceSession.swift#L277-L307)可主动刷新。[屏幕捕获](https://github.com/milind-soni/tiptour-macos/blob/f2740fc0f54dc5eabd231b0975aa934faad216a9/TipTour/Perception/CompanionScreenCaptureUtility.swift#L47-L114)排除自身窗口，[动作执行](https://github.com/milind-soni/tiptour-macos/blob/f2740fc0f54dc5eabd231b0975aa934faad216a9/TipTour/Actions/ActionExecutor.swift#L396-L457)对接 Rust 驱动。周期采集适合节省指导模式的流量。若目标在两次采样之间出现又消失，需要本地连续观察与事件触发补拍。

## 五、复算存档数据，拆开三种速度

以下为直接读取固定提交内的 JSON 或 JSONL 复算的中位数，未发送模型请求。偶数样本取中间两项均值。没有把不同环境的数值合并成产品排名。

| 数据与样本 | 起止点 | 复算结果 | 解读 |
|---|---|---|---|
| Opensky [已连接账户](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/docs/benchmarks/scroll-chatgpt.jsonl)和[全本地](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/docs/benchmarks/scroll-local.jsonl)，各去掉设置行与一次预热，各 10 次 | 末个有声块至离屏 Electron 窗口首次变化 | 266.15 / 267.15 ms，两组各 10 次成功 | 两组滚动均为本地指令。连接账户的语音识别中位耗时 120.6 ms，与静音判定重叠。不能代表视觉模型速度 |
| Opensky [变色测试](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/docs/benchmarks/gemini.jsonl)，每路 4 次 | 连接发起至就绪，另测最后音频块发出至动作请求可执行 | Google Gemini 4 Live 建连 830.5 ms，动作 1,311 ms。OpenRouter Gemini 3.8 Live 建连 3,471 ms，动作 1,159.5 ms | 两组各 4 次命中。画面为内存中 400 × 300 图片，动作是给颜色加标签，在模拟桌面真正执行前停表。[作者方法](https://github.com/saadkamal/opensky/blob/4c1b65e199a25457c8016cfb10d27100ceb5aba6/docs/latency.md#L21-L46) |
| Freefall [原始组](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/benchmarks/speed-baseline.json)与[提前显示组](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/benchmarks/speed-step2-target-feedback.json)，click 各 30 次 | 语音末尾至目标预览，以及到模拟动作确认 | 预览 2,435 → 2,030 ms，动作 2,460 → 2,467 ms | 模拟条件下，预览提前 405 ms，真实动作时钟没有相应改善。这里只测试排程 |
| Freefall [冷启动组](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/benchmarks/speed-codex-baseline.json)与[预热组](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/benchmarks/speed-codex-step3-warm-provider.json)，search 各 30 次 | 语音末尾至模拟动作确认 | 2,453 → 917 ms | [实验设定](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/BENCHMARKS.md#L153-L188)人为加入 1,500 ms 进程启动成本。说明能把启动藏进语音期，无法预测真实 Codex 服务的节省值 |

**取舍**　借鉴 Freefall 的会话生命周期与动作回执、Opensky 的提前识别、Open Skydive 的可重叠审核、DeskDive 的版本检查和 OpenUltron 的语义定位。首个工作假设是减少一次完整的云端视觉往返通常比再节省几毫秒截图更有价值，详见 [核心架构说明](../ARCHITECTURE.md) 与 [架构回归检查集](../Sources/PlumeChecks/main.swift)。
