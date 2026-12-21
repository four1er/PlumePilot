# PlumePilot

**面向 macOS 的原生开源实时桌面协作助手（Open-Source Skydive-Class Real-Time Desktop Co-Pilot）**

[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B%20(Apple%20Silicon%20%2F%20Intel)-111827)](#五编译安装与配置指南)
[![Swift](https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138)](#二系统架构设计)
[![Latency](https://img.shields.io/badge/E2E%20Turn%20Latency-~660--930ms-10B981)](#四实测全链路性能表现)
[![License](https://img.shields.io/badge/License-MIT-3B82F6)](LICENSE)

`PlumePilot` 是一款使用纯原生 **Swift 6（Strict Concurrency）** 从零构建的 macOS 实时多模态桌面协作应用，对标 OpenAI Skydive 的核心交互范式：**用户只需开启一次会话，助手即可在后台持续听到用户说话、实时观察主屏幕变化、融合系统无障碍树与端侧神经网络视觉理解当前界面、与用户并肩操作电脑，并在任意时刻毫秒级响应用户的开口打断、中途改口或物理键鼠接管。**

项目坚持 **100% 通用系统级架构（Zero Case-Specific Hacks）**：不针对任何特定应用或网页编写硬编码补丁，所有感知、定位、输入、滚轮与闭环纠偏均建立在操作系统窗口服务与视觉反馈不变量之上。

- 深度架构文档：[ARCHITECTURE.md](ARCHITECTURE.md)
- 前期技术与同类开源工作调研：[docs/RESEARCH.md](docs/RESEARCH.md)

---

## 目录

- [一、核心能力概览](#一核心能力概览)
- [二、系统架构设计](#二系统架构设计)
- [三、我们做了哪些核心工程优化](#三我们做了哪些核心工程优化)
- [四、实测全链路性能表现](#四实测全链路性能表现)
- [五、编译、安装与配置指南](#五编译安装与配置指南)
- [六、使用说明与全局快捷键](#六使用说明与全局快捷键)
- [七、WebRTC 传输边界分析与未来演进路线图 (TODO)](#七webrtc-传输边界分析与未来演进路线图-todo)

---

## 一、核心能力概览

| 维度 | 核心能力说明 |
|---|---|
| **实时主屏感知** | `ScreenCaptureKit` 30fps 持续观测 Mac 主屏幕 (`CGMainDisplayID`)，在系统合成层自动排除自身 HUD 与标注覆盖层（零视觉自污染），本地 `32×18` 感知亮度差分过滤时钟跳秒与光标闪烁 |
| **混合双模 UI 感知** | **原生/Web/IDE 窗口**：内容优先遍历 + WindowServer 实时 Z-Order 遮挡剔除 + 自定义 `AXUnknown` 隐藏原生控件空间解盲；<br/>**自绘/无 AX 窗口**（Qt / DirectUI / Flutter / `<canvas>` / WebGL / 游戏）：按 `6×4` 主内容画布覆盖率自动并行调用端侧 **Apple Neural Engine (`Vision`)** 硬件 ROI 识别（带 `>=94%` 投机 ROI 覆盖率校验与主窗/弹出子窗并集保真） |
| **2D CSG 三层高精度定位** | **Tier 1**：Set-of-Mark `#ID` + **2D 构造实体几何 (CSG)** 最大净空表面求解（自动扣除嵌套子按钮孔洞、折行 `kAXRangeForLine` 拆分与 `AXUIElementCopyElementAtPosition` 命中归属验证）+ `invoke_menu` 菜单零偏移直调；<br/>**Tier 2**：全链路统一 `0..1000 × 0..1000` 归一化坐标 + 截图边缘 `100..900` 视觉刻度标尺；<br/>**Tier 3**：上一拍真实落点洋红色十字准星（`⊕`）视觉本体感觉自纠偏 |
| **流式神经语音与跨模态纠偏** | macOS 26+ 原生端侧 **`SpeechAnalyzer` / `SpeechTranscriber` + `SpeechDetector` 神经 VAD**（向下兼容 `SFSpeechRecognizer`），实时注入主屏控件词与 `InstalledAppCatalog` 全量本机应用热词，支持分层轮转 N-Best 与低置信度声学片段多模态锚定；**默认高稳态非全双工模式**（零无效投机请求），同时提供实验性**全双工超标量模式**手动切换开关 |
| **全兼容原生桌面执行** | **双层 IME 免疫文本注入**（单行直接发送硬件 UTF-16 Unicode 字符流，零剪贴板污染；多行/长文本采用串行化事务剪贴板恢复）+ 失焦单行框自愈点击与免菜单行选清空；完整触控板手势相位平滑滚轮；跨屏 `LaunchServices` 可靠激活与副屏目标窗口按需归位主屏 |
| **冻结核心与闭环核验** | 单轮 `0` 响应死动作硬门禁（`forbiddenDeadActions` + 语义签名防循环，动态观测周期自动复位）、事务级时间线提交（拒绝中止轮次残留孤儿旁白）、状态感知微批次 `SafetyPolicy`；由 **101 项自动化回归检查与 `FROZEN-A ~ FROZEN-X` 只增不减稳定性契约**守护底座 |
| **非侵入灵动胶囊与护栏** | 无标题栏顶部居中卡片在实时语音会话中自动收缩为 `436 × 40pt` 单行灵动胶囊（执行期自动鼠标穿透）；默认「实时协作」平时不烦人，密码框硬拒绝读取/代填，支付/删除/外发/高危命令琥珀色高亮必拦（支持直接语音说“确认 / 取消”），双击 `Esc` 随时 0ms 急停 |
| **多模型后端与全链路看板** | 默认接入极速 **DeepSeek V4.1 Flash (`deepseek-flash` 原生 SSE)**，同时支持 Codex 持久守护进程、OpenAI Responses WebSocket、Anthropic Claude、Google Gemini、Ollama 本地模型及任意 OpenAI 兼容接口；内置 `⌘D` 全链路毫秒级调试看板 |

---

## 二、系统架构设计

### 2.1 全链路实时数据流与控制闭环

```mermaid
flowchart TB
    Mic["AVAudioEngine 持续拾音"] --> Voice["VoiceStream<br/>自适应底噪 + 实词确认两段式抢占 + 本机流式 ASR"]
    Voice -->|"阶段1: ~45ms 起音 Freeze"| Gate["ActionGate 原子执行门控"]
    Voice -->|"阶段2: 抢占在途推理 + 说话期并行预采样"| Session["SessionController<br/>闭环编排 · 无响应复核 · 周期震荡熔断"]

    MainDisp["Mac 主屏幕 (CGMainDisplayID)"] --> SCK["PrimaryScreenStream<br/>30fps 采集 (排除自身 PID) + 32x18 LumaSignature"]
    MainDisp --> AX["AXInspector Actor<br/>内容优先双桶遍历 + Z-Order 遮挡剔除 + 副屏归位"]
    SCK -->|"稀疏 AX / Canvas 窗口双核并行"| Vision["VisionPerception (Apple Neural Engine)<br/>硬件级 ROI 中英布局识别 + IoU 空间去重"]

    SCK --> SoM["SoMAnnotator (CoreGraphics + CoreText)<br/>#ID 防重叠胶囊 + 0..1000 边缘标尺 + ⊕ 落点准星"]
    AX --> SoM
    Vision --> SoM
    SoM --> Session

    Session <-->|"单帧 SoM + 紧凑无 null JSON / SSE 流式直出"| Router["ModelRouter<br/>DeepSeek V4.1 Flash · Codex · OpenAI WS · Claude · Gemini · Ollama"]
    Session --> Policy["SafetyPolicy + 动态空间复核<br/>常规自动放行 / 密码硬拒 / 支付·删除·外发必拦"]
    Policy --> Actuator["DesktopActuator Actor<br/>实时中心 CGEvent · 事务剪贴板输入 · 触控板手势相位滚轮"]
    Gate --> Actuator
    Actuator --> MainDisp

    Session --> Canopy["CanopyOverlay 全屏穿透引导层<br/>状态呼吸边框 · 点击波纹 · 框/圆/箭头视觉标注"]
    Session --> Debug["DebugPanelView (⌘D / --debug)<br/>分段耗时瀑布 · 完整 Prompt · SoM 实拍帧 · 流式原始输出"]
    Phys["用户物理键鼠 / 全局双击 Esc"] --> Arbiter["InputArbiter (过滤 0x534B5944 魔数签名)"]
    Arbiter -->|"大幅移鼠接管 / 双击 Esc 0ms 急停"| Gate
    Arbiter --> Session
```

### 2.2 关键架构边界设计

1. **多显示器主屏隔离准则（Primary-Display Invariant）**
   - 在多显示器环境下，`PlumePilot` 严格只实时采集和操作 **Mac 主屏幕 (`CGMainDisplayID`)**，所有合成指针轨迹均被硬钳制在主屏安全矩形内，不会误入副屏。
   - **按需单窗口归位**：仅当用户指令明确调用 `open_app` / `open_url` 打开或切换到某应用，且该应用的活动窗口当前位于副屏时，`AXInspector` 才会通过 Accessibility 将**这一个活动窗口**平移并缩放到主屏可见工作区；副屏上的终端、文档或聊天窗口一律原封不动。
   - **跨屏焦点防串扰**：当用户焦点停留在副屏窗口而口头指令操作主屏窗口时，`DesktopActuator` 在滚动、快捷键与输入前会自动校验并激活主屏目标点所属窗口，杜绝键盘/滚轮事件泄漏到副屏。

2. **`PlumeCore` 与 `PlumePilot` 双层解耦**
   - **`PlumeCore`（零 AppKit 依赖纯逻辑核心）**：封装 `0..1000` 归一化几何与窗口归位计算 (`Geometry.swift`)、2D CSG 可点击表面求解器与窗口/ROI 空间算子 (`Observation.swift`)、三通道点击解析与执行契约 (`ClickChannel.swift`)、动作与状态感知 `SafetyPolicy` (`Actions.swift`)、30fps 时序目标追踪 / 2×2 正则化 Lucas-Kanade 光流相位分割 / `TemporalEpistemicGate` (`TemporalObservation.swift`)、单调撤销水位线门控与分层轮转 N-Best 语音组装器 (`ControlGate.swift`)、确定性轮次/死动作闭环状态机 (`TurnStateMachine.swift`) 以及前缀缓存友好型提示词构建器 (`PromptBuilder.swift`)，可通过 `PlumeChecks` 在无 GUI 环境下秒级完成 **101 项确定性架构与冻结契约回归测试**。
   - **`PlumePilot`（macOS 原生实时引擎与宿主）**：负责 `ScreenCaptureKit` `1344×756` (28×28 ViT Patch 对齐) 帧流、零锁争用版本化句柄库 (`ObservationHandleStore`)、后台 `AXInspector` Actor、端侧 ANE `VisionPerception`、因果世界状态热缓存 (`WorldStateCache`)、CoreGraphics 双阶段 `SoMAnnotator`、`SpeechAnalyzer` 流式语音 (`VoiceStream` / `DuplexVoiceCoordinator`)、`ModelRouter` 多后端流式客户端、`DesktopActuator` 硬件事件合成、`InputArbiter` 物理接管仲裁、顶部灵动胶囊 HUD、`CanopyOverlay` 穿透图层与全链路 `DebugPanelView`。

### 2.3 仓库目录结构

```text
PlumePilot/
├── .github/workflows/release.yml  # GitHub Actions macOS 自动化回归检查与 .dmg/.zip Release 打包流水线
├── Package.swift                  # Swift 6.0 包定义 (PlumeCore / PlumePilot / PlumeChecks)
├── ARCHITECTURE.md                # 系统架构与实时控制链路详述
├── Resources/
│   └── Info.plist                 # macOS 应用包配置与 TCC 权限说明 (dev.plumepilot.mac)
├── Sources/
│   ├── PlumeCore/                 # 纯核心域：几何变换、2D CSG 与空间算子、三通道点击、时序追踪与光流相位门控、动作与护栏、状态机、Prompt 构建
│   ├── PlumePilot/                # macOS 原生层：版本化句柄库、因果感知热缓存、AX+Vision 双模感知、时序观测器 (TemporalObserver)、SoM 标注、流式语音、模型路由、执行器、HUD
│   └── PlumeChecks/               # 101 项核心架构与 FROZEN-A..X 只增不减稳定性契约检查套件
├── docs/
│   └── RESEARCH.md                # OpenAI Skydive 机制考证与同类开源桌面 Agent 架构对比
└── scripts/
    ├── build-app.sh               # Release 编译、矢量图标生成、签名校验与 .app 打包脚本
    └── icon.swift                 # 纯 CoreGraphics 原生应用图标生成器
```

---

## 三、我们做了哪些核心工程优化

围绕真实多应用桌面轨迹中的**端到端延迟、自绘界面失明、VLM 坐标偏移、输入法冲突、环境底噪误打断、开环空点与高速动态场景丢失**痛点，我们落地了 9 项通用系统级优化：

### 1. 模型推理与输出协议极速瘦身（端到端提速 ~8×）
- **热连接预热与原生 SSE 直连**：会话启动瞬间并行向推理端点发起 TLS 连接预热（`/models` 握手约 `160–300ms`，完全藏入会话初始化），默认对接 **DeepSeek V4.1 Flash (`deepseek-flash`)** 并显式关闭冗余思维链 (`"thinking": {"type": "disabled"}`)。
- **紧凑无 `null` JSON 契约**：针对非强制严格 Schema 的流式接口设计了省略一切空选填键的 `compactJSONContract`，将单轮输出从 `~140 tokens` 压缩至 **`~25–35 tokens`**，流式生成耗时稳定在 **`95–170 ms`**。
- **单帧高信息密度传输**：用单张带有 `#ID`、边缘标尺和上一拍 `⊕` 落点准星的当前帧替代“前后双帧对比上传”，将图像上传体积与模型侧 ViT Patch Token 数直接减半。
- **目标钉选与有界滚动上下文**：`ConversationTimeline` 采用最多 16 条的滚动窗口并始终在顶部独立钉选 `=== ACTIVE USER GOAL ===`，既防止多轮操作后上下文膨胀拖慢 TTFT，又确保长链路任务不丢失原始意图。

### 2. 全双工超标量流水线：后台热缓存 (`WorldStateCache`) + 投机预推理 + 边说边动 (v0.7)
- **常驻事件驱动感知热缓存 (`WorldStateCache`)**：不再等到轮次开始才串行截屏、扫 AX 树与做 Base64 编码。每当桌面画面稳定（`55ms` 防抖）或应用焦点切换，后台自动在主线程外并行完成 `AX // Vision` 扫描 + `SoM` 绘制 + `Base64 Data URL` 预编码，并通过 `mutationEpoch` 版本栅栏与单飞任务合并确保 **关键路径取图 `0.0 ms` 且绝不读取过期 `#ID`**。
- **自适应快慢双阈值端点 + `180ms` 微停顿投机预推理 (`Speculative Preflight`)**：
  - 完整祈使句静音阈值从固定 `680ms` 动态收敛至 **`350ms`**（句尾含 `"打开 / 输入 / 把 / 然后"` 等悬空未完词时自动放宽至 `660ms` 防截断）；
  - 说话出现 **`180ms` 微停顿**时，后台立即复用 HTTP/2 多路并发流向模型发起投机 SSE 请求，动作挂在 `CommitBarrier` 后；当端点确认且规范化句意一致时，`0ms` 重发直接放行屏障，把 `200~350ms` 的模型 TTFT 彻底藏进闭嘴停顿期。
- **三路全双工意图分流与句内分句流水线 (`Clause Pipelining`)**：
  - 解除“听话”与“执行”的粗暴互斥：执行途中开口说 `"不对 / 别点 / 算了"` 立即 `0ms` 抢占中止；说 `"然后再... / 接着..."` 自动解冻放行当前步骤并行完成，并将新指令推入 `AsyncIntentQueue` 无缝续接；
  - 复合长句（如 `"先打开 Safari，然后搜索..."`）在识别出前半句安全可逆动作（`open_app` / `open_url` / `scroll` / `move`）时直接**边说边提前执行**，点击与输入类修改动作则严格等整句端点确认后落盘。
- **SSE 首步抢跑预滑鼠 (`Pointer Pre-Glide`) 与 1-VSync 帧同步**：JSON 契约将 `steps` 前置紧随极短 `narration`，流式闭合首个 `steps[0]` 瞬间即异步将光标平滑滑移至目标 `#ID` 悬停待命，释放屏障瞬间 `0ms` 滑鼠直接点击；动作后帧等待压缩至 `1 VSync (32ms)` 事件唤醒。

### 3. 混合双模感知：稀疏 AX 窗口下的 ANE 硬件 ROI 并行视觉融合
- 针对 Qt、DirectUI、Skia、Flutter、游戏以及浏览器 `<canvas>` / WebGL 等不暴露无障碍树的界面，`VisionPerception` 按**活动窗口内部空间控件密度**自动介入（原生 AX 丰富窗口 `0ms` 零开销）。
- 采用 Apple Vision 原生硬件级 `request.regionOfInterest` 限定在当前活动窗口矩形内（既彻底规避了 `ScreenCaptureKit` BGRA 子图裁剪时的行步长纹理错位，又杜绝背景窗口文字串入 `#ID`），并与 `AXInspector` **双核并行执行**后在 `<0.3ms` 内完成 IoU 空间去重与阅读顺序编号。

### 4. WindowServer Z-Order 遮挡剔除与深层控件发现
- `AXInspector` 结合 `CGWindowListCopyWindowInfo` 实时窗口层级计算遮挡矩形，精准剔除被上层窗口或模态弹窗盖住的底层“幽灵按钮”（彻底解决多窗口重叠时的错位 `#ID` 污染）。
- 支持顶层右键弹出上下文菜单（`AXMenu`）、IDE/浏览器标签页（`AXTab` / `AXRadioButton`）内嵌关闭按钮（`×`）下探、树形列表行（`AXRow` / `AXOutlineRow` / `AXCell`）、纯图标按钮 `AXHelp`（`toolTip`）提示提取，以及 Unicode `Cf/Cc/Co` 零宽水印字符清洗。

### 5. 全链路 `0..1000` 归一化坐标空间 + 边缘刻度尺 + `⊕` 本体感觉准星
- 主流多模态模型（DeepSeek / Qwen-VL / Gemini / Claude）的视觉定位权重天然对齐 `[0, 1000] × [0, 1000]` 归一化空间。全链路统一 `0..1000` 坐标消除了 `1280×720` 长宽比换算带来的 `~200pt` 系统性偏移。
- `SoMAnnotator` 在每帧截图顶边与左边绘制高对比 `100..900` 归一化刻度尺，并用洋红色十字准星（`⊕`）标出上一拍指针动作的真实落点，使模型具备直觉级空间纠偏能力。

### 6. 输入法免疫的事务级文本输入与全兼容硬件事件合成
- **IME 免疫文本输入**：直接逐键发送 `CGEvent` 在开启中文拼音/日韩输入法时会被系统预编辑候选框拦截污染。`DesktopActuator` 采用事务级剪贴板注入：完整备份用户当前多格式 `NSPasteboardItem` → 写入带 `org.nspasteboard.TransientType` 瞬态标记的目标文本 → 触发 `⌘V` → `120ms` 后无感还原用户剪贴板，在中英混输、代码符号与网址输入下 **100% 零乱码、零输入法干扰**。
- **零偏移真实点击驱动**：所有常规 `#ID` 控件在解析实时 `AXBounds` 中心并平滑滑入光标后，统一派发真实硬件级 `CGEvent` 点击（规避部分自定义 `NSButton` 子类 `AXPress` 空实现假返回 `.success` 却不触发 `mouseDown:` 的问题）。
- **人体工学触控板手势滚轮**：显式引入 `"direction": "down"|"up"|"left"|"right"` 消除跨模型 `deltaY` 正负号歧义；按 `kCGScrollPhaseBegan → Changed → Ended` 发送完整触控板手势生命周期并同时写入像素与行级分量，默认单步校准为 `260px`（约半屏，保留 2~3 行上下文衔接）。

### 7. 实词确认抗噪语音打断、语气词无损过滤与尾音拼接
- 仅靠音频 RMS 能量触发打断极易被环境底噪、风扇或键盘声误伤。`VoiceStream` 要求本机 ASR 实际解码出文字才触发阶段 2 抢占；纯杂音在 `450ms` 后自动解冻。
- 自动过滤独立语气词（`"啊"`、`"呃"`、`"嗯"`、`"um"`）而不重置当前任务目标或防循环计数器；对 `<1.8s` 短停顿吐出的中英混说后缀（如文件名尾缀 `.py`）自动无缝拼接为完整指令。

### 8. 引擎级乐观 `completed` 闭环核验与顶部灵动胶囊穿透
- 当模型以 `status: "completed"` 执行点击/拖拽/滚动/输入时，引擎在 `240ms` 内检测 `LumaSignature.hasAnyLocalizedFeedback`：即使只有单个按钮高亮或图标切换也能立即判定生效并 `0ms` 收工；若屏幕完全 `0` 变化，则自动唤醒 1 次闭环复核（严格禁止空步谎报完成）。
- 顶部居中无边框 HUD 在进入实时语音会话后自动收缩为 `436 × 40pt` 单行灵动胶囊，且在每次合成动作执行期间自动开启 `ignoresMouseEvents = true` 与半透明穿透，绝不遮挡屏幕顶部标签栏点击。

### 9. 真实多轮记忆 + 30fps 因果时序观测与认知安全门禁 (`v0.9.0`)
- **真实多轮 `messages[]` 记忆与语义动作回执**：引入读写分离工具语义、不可变动作回执与前后元素差分 (`UIElementDelta`)，上一帧保留轻量化视觉记忆，大幅提升长链网页与自绘 `<canvas>` 连续操作稳定性；新增单行 `<textarea rows="1">` `clearFirst` 清空重输与双边 `.sparseInterior` OCR 支持。
- **30s 零拷贝 CoW 环形缓冲 + 2×2 Lucas-Kanade 光流相位分割**：`PrimaryScreenStream` 扩展至 `30s` / `560` 变化帧（静止帧零拷贝共享不挤占预算），配合因果单调水位线 (`causalEpisodeFloorMs`) 杜绝跨轮次误读旧帧；`TemporalMotionGate` 使用按 X 分带的 2×2 正则化 Lucas-Kanade 光流区分纯纵向抬升与横向/弧线交换，结合双尺度模板追踪与清洁静置帧重锚定，精准锁定高速动态目标终态。
- **`AUTO_REARM` 连续追踪与单局即停契约**：明确区分“帮我玩一局”默认胜负 1 次后自动收敛与显式 `"watch": true` / HUD 连续模式下的 `0ms` 下一局自动重布防；动态观测周期结束后自动调用 `resetLoopHistoryForNewObservedCycle()`，消除连续同位获胜误触 `LOOP_GUARD`。
- **`TemporalEpistemicGate` 与流式容错优化**：自动连续观测轮次硬拦截未获追踪确认的盲点误点击；增量括号平衡 JSON SSE 早停消除尾部幻觉等待；快速结构化续步保持 `.none` 推理深度，并在上游返回空内容时自动回退重试一次。

---

## 四、实测全链路性能表现

测试环境：**Apple Silicon Mac（macOS，主屏 `1920×1080 @2x` Retina，观测编码帧 `1280×720`，默认后端 `DeepSeek V4.1 Flash` 原生 SSE，`thinking: disabled`）**。以下数据取自内置 `DebugPanelView` 真实桌面跨应用交互轨迹日志：

### 4.1 单轮全链路分段耗时拆解

| 链路阶段 | 实测耗时范围 | 说明 |
|---|---:|---|
| **语音静音端点 → 最终 ASR 收敛** | `24 – 67 ms` | 说话期间实时流式转写，句尾静音判定后极速收敛 |
| **主屏帧快照 + SoM / 标尺 / 准星渲染编码** | `5 – 15 ms` | CoreGraphics + CoreText 渲染 `#ID` 胶囊、边缘标尺与 ImageIO JPEG 编码 (`~170–220 KB`) |
| **AX + ANE Vision 混合感知（说话期预热）** | **`0 ms` 额外等待** | 在用户说话期间后台并行完成（未预热的自动续步轮次双核并行耗时约 `150 – 270 ms`） |
| **Prompt 与紧凑上下文构建** | `0.6 – 8 ms` | 约 `1,800 – 3,100` 字符（含钉选目标、最近时间线与 `0..1000` `#ID` 控件表） |
| **模型首字延迟 (Model TTFT)** | `272 – 515 ms` | `deepseek-flash` 热连接单帧视觉理解到吐出首个流式 Token |
| **模型流式 JSON 生成 (Stream Generation)** | `95 – 175 ms` | 紧凑无 `null` 协议仅约 `28 – 45` 个流式 chunk，边生成边在 HUD 实时刷新 `narration` |
| **模型推理总计 (Model Total)** | **`470 – 675 ms`** | `TTFT + Stream Generation` |
| **安全护栏校验 + 本地桌面动作执行** | `69 – 260 ms` | 快捷键 `~69ms`、精准滑入点击 `~105–150ms`、平滑触控板滚动/剪贴板输入 `~140–260ms` |
| **端到端单轮总耗时（说完话 → 桌面动作完成）** | **`660 – 930 ms`** | **稳定进入亚秒级（Sub-Second）实时交互闭环** |

### 4.2 架构优化前后对比

| 指标 | 初版基线（冷进程 + 双图 + 16 字段冗余 Schema） | 当前版本 `v0.6.0`（热连接 SSE + 单帧混合 SoM + 紧凑协议） | 提升幅度 |
|---|---:|---:|---|
| 模型推理总耗时 | `~5,800 – 6,500 ms` | **`470 – 675 ms`** | **~10× 更快** |
| 说完话 → 桌面动作完成总耗时 | `~6,800+ ms` | **`660 – 930 ms`** | **~8× 更快** |
| 无 AX 自绘应用（Qt / DirectUI / Canvas）可用 `#ID` 数 | `0 – 1`（盲猜像素偏移 `~200pt`） | **`20 – 65+` 个端侧视觉融合 `#ID`** | 从不可用到零偏移命中 |
| 环境杂音误打断率 | 高（仅靠 RMS 能量阈值易误杀轮次） | **实词确认 + `450ms` 自动解冻自愈** | 连续语音会话稳定运行 |

---

## 五、编译、安装与配置指南

### 5.1 直接下载预编译安装包（GitHub Releases）

可直接前往 [GitHub Releases](https://github.com/four1er/PlumePilot/releases) 下载由 GitHub Actions CI 自动构建的 `.dmg` 或 `.zip` 安装包（同时保留 `v0.6.0` 首版基线、`v0.8.0` 与最新 `v0.9.0` 版本供并列对比）：

```bash
# 首次打开 CI 构建的开源 Ad-hoc 签名版时，先清除 macOS 下载隔离属性即可直接运行：
xattr -cr /Applications/PlumePilot.app
open /Applications/PlumePilot.app --args --debug
```

### 5.2 从源码编译要求

- **操作系统**：macOS 14.0 Sonoma 及以上（Apple Silicon M 系列芯片可获得最佳 Apple Neural Engine 端侧视觉融合性能；macOS 26+ 自动启用原生 `SpeechAnalyzer` / `SpeechDetector` 神经流式语音管线）
- **编译工具链**：Swift 6.0+（安装 Xcode 16/26+ 或 `xcode-select --install` Command Line Tools 均可直接编译）

### 5.3 克隆与编译打包

```bash
# 1. 克隆仓库
git clone https://github.com/four1er/PlumePilot.git
cd PlumePilot

# 2. 运行全部 101 项核心架构与 FROZEN-A..X 稳定性契约回归检查（约 2 秒）
swift run PlumeChecks

# 3. 编译 Release 二进制、生成图标并打包为 dist/PlumePilot.app
./scripts/build-app.sh

# 4. 运行应用内端到端生命周期 + Vision/SoM 渲染自检
./dist/PlumePilot.app/Contents/MacOS/PlumePilot --self-test
```

> **开发调试小贴士（固定本地签名保留 macOS TCC 权限）**：
> 默认 `./scripts/build-app.sh` 使用 Ad-hoc 签名（`-`）。如果你在本地频繁修改源码重编译，可以在「钥匙串访问 (Keychain Access)」→「证书助理」→「创建证书」中创建一个名为 `OpenSkydive Local Dev` 的自签名**代码签名（Code Signing）**证书，随后使用：
> ```bash
> SIGN_IDENTITY="OpenSkydive Local Dev" ./scripts/build-app.sh
> ```
> 这样每次重新打包后，macOS 的「屏幕录制」与「辅助功能」授权都会持久保留，无需重复勾选权限。

### 5.4 安装与启动

你可以直接运行 `./dist/PlumePilot.app`，或将其拖入 `/Applications`：

```bash
# 标准启动（顶部居中显示悬浮控制舱 + 菜单栏常驻图标）
open ./dist/PlumePilot.app

# 开启全链路实时调试看板启动（自动在副屏或主屏打开毫秒级耗时与模型输入/返回监控面板）
open -a ./dist/PlumePilot.app --args --debug
```

### 5.5 配置模型供应商与 API Key

`PlumePilot` 不会在任何日志、调试转储或代码库中暴露密钥。支持以下两种安全配置方式：

1. **应用内图形界面配置（推荐，存入 macOS 系统钥匙串 Keychain）**：
   点击悬浮窗右上角 `⚙️`（或按 `⌘,`）打开设置面板，选择模型供应商、模型名称并填入 API Key 保存即可。
2. **环境变量或 `~/.env` 文件自动加载**：
   未在钥匙串中手动覆盖时，客户端会自动读取进程环境变量或 `~/.env` 中的对应变量：

| 供应商选项 | 默认推荐模型 | 环境变量名 (`~/.env`) | 默认 Base URL / 说明 |
|---|---|---|---|
| **DeepSeek (V4.1 Flash)** *(默认推荐)* | `deepseek-flash` | `DEEPSEEK_API_KEY` | `https://api.deepseek.com`（极速 SSE，默认关闭 thinking） |
| **Codex 账户 (持久会话)** | `gpt-6.1-terra` | 无需 API Key | 复用本机已登录的 `codex app-server` 持久守护进程 |
| **OpenAI API (Responses WS)** | `gpt-6.1-terra` | `OPENAI_API_KEY` | `https://api.openai.com/v1`（持久 WebSocket + 增量续接） |
| **Anthropic Claude** | `claude-sonnet-4-5` | `ANTHROPIC_API_KEY` | `https://api.anthropic.com/v1` |
| **Google Gemini** | `gemini-2.5-flash` | `GEMINI_API_KEY` | `https://generativelanguage.googleapis.com/v1beta` |
| **OpenAI 兼容接口** | `openai/gpt-4.1` | `OPENAI_COMPATIBLE_API_KEY` | 支持 OpenRouter / Qwen / vLLM 等任意自定义 Base URL |
| **Ollama 本地模型** | `qwen3-vl:8b` | 无需 API Key | `http://127.0.0.1:11434`（纯本地离线视觉模型） |

### 5.6 首次运行系统权限授予

点击悬浮窗右上角 `⚙️` 打开设置页，上方「系统权限状态」卡片可一键跳转并检查 4 项 macOS 权限：
1. **屏幕录制（Screen Recording）**：用于 `ScreenCaptureKit` 实时观测主屏画面（自动排除助手自身窗口）。
2. **辅助功能（Accessibility）**：用于读取前台控件树与驱动主屏点击、输入和滚动。
3. **麦克风（Microphone）** & **语音识别（Speech Recognition）**：用于开启实时流式语音协作与中途开口打断（若仅使用文字输入框模式则非必需）。

---

## 六、使用说明与全局快捷键

### 6.1 三种协作执行模式

可在悬浮窗顶部下拉菜单随时切换：
- **实时协作（默认）**：「平时不烦人、关键处必拦」——常规点击、搜索、输入、滚动与打开应用全自动丝滑流转；遇到密码框自动停手交还给你本人输入；遇到**支付、删除、对外发送或高危终端命令（如 `rm -rf`、`sudo`）**时在屏幕目标上弹出琥珀色高亮框暂停，你可以点击「允许执行」或直接对着麦克风说 **“确认” / “取消”**。
- **逐次确认**：每一步动作执行前均先在主屏高亮预览目标位置并等待你确认。
- **仅视觉引导**：绝不注入任何鼠标点击或按键，仅通过全屏穿透图层（`CanopyOverlay`）在主屏上画框、画圈、箭头与文字标签一步步引导你亲自操作。

### 6.2 语音与文字无缝混用

- **开启实时语音协作**：点击 `🎙 开启实时协作`，顶部面板会自动收缩为精巧的 **`436 × 40pt` 单行灵动胶囊**。之后无需唤醒词，直接自然说话即可连续下达任务；助手正在执行时你随时开口说话即可实时打断并改口。
- **随时切入文字输入**：在灵动胶囊模式下点击右侧 `⌨️` 图标（或按 `⌃⌥ Space`）即可临时展开文字输入框，回车发送后自动收回胶囊。

### 6.3 全局快捷键与紧急接管速查

| 快捷键 / 交互动作 | 功能说明 |
|---|---|
| `⌃⌥ Space`（Ctrl + Option + Space） | 全局唤出/隐藏悬浮舱；在语音灵动胶囊态下按下可快速展开文字输入框 |
| **连按两次 `Esc`**（任意应用焦点下） | **最高优先级 0ms 全局紧急急停**：立即中止一切推理与键鼠动作并清空屏幕标注 |
| `⌃⌥ .`（Ctrl + Option + `.`） | 全局紧急停止当前操作（与双击 `Esc` 等效） |
| 单按一次 `Esc` | 清空主屏上的视觉引导框/箭头标注，或取消当前待确认的高危拦截动作 |
| 语音说出 **“停 / 停一下 / 别动 / 取消 / Stop”** | 本地 `0ms` 直接急停（不经过云端模型往返） |
| 语音说出 **“确认 / 允许 / 继续 / Yes”** | 在高危操作拦截暂停时，直接通过语音放行待确认步骤 |
| **大幅晃动/拉拽物理鼠标（`>210pt`）** | 物理接管自动让权：助手立即中止当前自动化轮次，把控制权交还给你 |
| `⌘D`（当 PlumePilot 窗口激活时）或点击 `🐞` | 打开「全链路耗时与模型输入/返回实时调试面板」（最新 4 轮诊断会自动以 `0600` 权限持久化至 `~/.plumepilot/latest-debug-trace.md`） |

---

## 七、WebRTC 传输边界分析与未来演进路线图 (TODO)

在实时多模态桌面助手架构中，**何时应该引入 WebRTC、何时引入 WebRTC 反而是负优化**，取决于模型服务端原生暴露的协议形态：

### 7.1 为什么对 HTTP/2 图文流式 VLM（如 DeepSeek V4.1 Flash / Claude / Qwen-VL）不应套壳 WebRTC？
- 这类极速多模态模型服务端只接收 `(Text + Image)` 请求并通过 HTTP/2 SSE 流式返回 JSON，**并不提供原生 RTP 音视频流接入端点**。
- 在 `PlumePilot` 原生单进程架构内，`ScreenCaptureKit` 帧缓冲区与 `AVAudioEngine` PCM 流已经处于同一地址空间（零跨进程序列化，`WorldStateCache` 热命中 `0 ms`）。如果在本地或中转网关额外引入一层 WebRTC（H.264 视频编码 + Opus 音频编码 + Jitter Buffer + 网关抽帧转 HTTP），只会平白增加 `50 – 120 ms` 的编解码与缓冲延迟，属于**负优化**。对于图文 SSE 模型，HTTP/2 多路复用热连接 + `180ms` 投机预推理 + SSE 首步抢跑已是传输延迟的物理最优解。

### 7.2 什么时候 WebRTC 才是真正的架构升级？（TODO 演进计划）
当且仅当后端对接**原生支持实时音视频流与服务端语义断句的端到端模型**（如 **OpenAI Realtime / GPT-Live WebRTC API** 或支持原生实时音频帧直连的多模态端点）时，WebRTC 具有不可替代的价值：
1. **消灭客户端本地 ASR 同音字损耗与静音等待**：麦克风 `20ms` 音频帧经 Opus RTP/UDP 直推模型服务端，由模型原生语义 VAD（Semantic Turn Detection）直接听懂语气、停顿和专有名词，彻底绕开本地离线 ASR 的同音词误识别。
2. **原生双向全双工语音回馈 + DataChannel 动作下发**：模型可通过下行音频轨实时开口与用户自然对话，同时经低延迟 `SCTP DataChannel` 触发本地 `#ID` Set-of-Mark 桌面工具调用，并在 UDP 层消除弱网环境下的 TCP 队头阻塞（Head-of-Line Blocking）。

### 7.3 Roadmap TODO
- [ ] **TODO 1 — 可选原生 WebRTC Realtime Provider (`RealtimeWebRTCClient`)**：面向 OpenAI Realtime / GPT-Live SDP 端点接入可选的原生 WebRTC 音频轨 + DataChannel 工具调用通道，与现有 `#ID` Set-of-Mark + `WorldStateCache` 执行底座无缝复用（采用“语音快脑直连 + 复杂视觉按需锚定”双模协同）。
- [ ] **TODO 2 — 端侧轻量语音活动与语义完结度打分器**：进一步精细化中英混说长句下的子句切分与投机命中率。
- [ ] **TODO 3 — 跨应用高频工作流记忆与用户偏好自学习**：在绝不引入硬编码补丁的前提下，记录用户习惯的快捷键映射与常用应用布局。

---

## License

本项目基于 [MIT License](LICENSE) 开源。
