# PlumePilot — 系统架构、2D CSG 感知与冻结核心控制链路设计 (v0.8.0)

`PlumePilot` 面向 **开源实时桌面协作助手（Open-Source Skydive-Class Co-Pilot）** 从零设计构建：开启会话后，系统持续聆听用户流式语音、持续观察 **Mac 主屏幕 (`CGMainDisplayID`)** 的动态变化、融合无障碍语义树与端侧 Apple Neural Engine 视觉布局识别理解界面、在前台与用户并肩操作电脑，并在任意时刻毫秒级响应用户的语音改口与物理键鼠接管。

前期调研与同类开源方案对比见 [docs/RESEARCH.md](docs/RESEARCH.md)。

---

## 一、六大核心架构不变量

### 1. 主屏唯一工作区 (`CGMainDisplayID`) 与按需副屏归位
- **观测与执行严格收敛于主屏**：实时采集、视觉标注图层与合成键鼠坐标强制锚定在 Mac 主屏幕（含菜单栏、Dock、主屏窗口、右键上下文菜单、下拉浮层与弹窗）。
- **合成器级零视觉自污染**：`ScreenCaptureKit` 通过 `excludingApplications: [selfPID]` 在系统合成层剔除助手自身的悬浮胶囊 HUD、调试面板与全屏 `CanopyOverlay` 穿透层，模型看到的永远是干净的桌面原始画面（随后仅叠加受控的 Set-of-Mark `#ID`、边缘标尺与落点准星）。
- **副屏非侵入边界**：仅当用户明确要求打开或切换到某应用/网页（`open_app` / `open_url`），且该目标应用的活动窗口位于副屏时，后台通过 AX 将**这一个活动窗口**平滑移入并适配到主屏可见工作区 (`visibleFrame`)；副屏上其他无关窗口绝不触碰。

### 2. 混合双模感知：AX 语义树 + 端侧 Apple Neural Engine 视觉融合
- **帧差门控视觉流 (`PrimaryScreenStream`)**：30fps `SCStream` 在本地计算极轻量 `32×18` 感知亮度网格签名 (`LumaSignature`, `<0.05ms`)，自动忽略时钟跳秒与光标闪烁，仅对实质界面变化或决策采样点按需编码。
- **内容优先双桶 AX 遍历 (`AXInspector`)**：优先遍历顶层右键上下文菜单 (`AXMenu`)、弹窗 (`AXSheet`/`AXPopover`) 与主窗口内容区 (`AXWebArea`/`AXScrollArea`/`AXOutline`)，结合 WindowServer 实时 Z-Order (`CGWindowListCopyWindowInfo`) 剔除被上层窗口遮挡的幽灵控件，展开标签页内嵌关闭按钮，提取 `AXHelp` 图标悬停提示，并在快照构建层硬剥离所有密码框 (`AXSecureTextField`) 文本与零宽水印字符。
- **端侧 ANE 视觉布局融合 (`VisionPerception`)**：依据窗口内空间控件覆盖密度自动触发（零特定应用硬编码）。遇到 Qt / DirectUI / Flutter / 游戏窗口或浏览器内 `<canvas>` / WebGL 视口时，调用 Apple Vision 原生硬件级 `regionOfInterest` 与 `AXInspector` **双核并行执行**中英双语布局识别，经 `<0.3ms` 空间 IoU 去重后统一分配 `#ID` 标签。

### 3. 三层高精度定位与视觉本体感觉 (Proprioception)
- **Tier 1 — Set-of-Mark `#ID` 零偏移锚点**：`SoMAnnotator` 使用 CoreGraphics + CoreText 在 `~3–5ms` 内于截图上渲染彩色边框与防重叠编号胶囊（`1, 2, 3...`），执行器实时解析控件最新中心并驱动指针滑入点击（支持 `#ID` 单击、双击、右键、悬停、滚动与输入）。
- **Tier 2 — 统一 `0..1000 × 0..1000` 归一化坐标 + 边缘刻度尺**：全链路兜底坐标统一对齐主流多模态模型预训练的 `0..1000` 归一化空间，并在截图顶部与左缘绘制 `100..900` 视觉刻度标尺，消除长宽比心算误差。
- **视觉落点准星 (`⊕`)**：每帧截图自动以高对比洋红色十字准星标出上一拍指针动作的真实落点，赋予模型“视觉本体感觉”，一旦点击纯图标或画布出现偏差即可在下一帧直觉纠偏。

### 4. 全双工超标量语音流水线：投机预推理、三路并听仲裁与边说边做
- **自适应快慢双阈值端点**：完整指令静音确认窗口从 `680ms` 动态压缩至 `350ms`（停止/确认口令 `280ms`；句尾带 `"打开 / 输入 / 把 / 然后"` 等未完悬空词时自动保持 `660ms` 耐心窗口防截断）。
- **`180ms` 微停顿投机预推理 (`Speculative Preflight` + `CommitBarrier`)**：说话中途出现 `180ms` 微停顿且字幕已稳定 `100ms` 时，后台立即复用 HTTP/2 多路并发流携带 `WorldStateCache` 热快照向模型发起投机 SSE 请求，并在流式吐出 `steps[0]` 闭合括号瞬间异步执行零副作用 **`Pointer Pre-Glide`（光标提前滑移至 `#ID` 悬停）**；当 `350ms` 端点确认且规范化句意一致时，`0ms` 重发直接开启 `CommitBarrier` 落点击。
- **三路全双工意图分流**：
  1. **急停 / 否定纠偏**（`"停 / 不对 / 别点 / 算了 / 换成..."`）：实时字幕阶段即 `0ms` 硬抢占取消在途轮次；
  2. **顺承追单**（`"然后再... / 接着... / 再往下滑..."` 或尾步收尾期）：立即解冻 `ActionGate` 放行当前动作并行完成，同时将新语音指令压入 `queuedFollowUpInstructions` 异步队列无缝续接；
  3. **句内安全前置动作边说边做 (`Clause Pipelining`)**：长句前半句识别出独立可逆动作（仅限 `open_app`、`open_url`、`scroll`、`move`）时在用户继续说后半句的同时提前上屏执行，实质修改型动作（`click`、`type`、`hotkey`、`drag`）严格等待整句端点确认。

### 5. 引擎级闭环核验、输入法免疫执行与防震荡熔断
- **乐观 `completed` 闭环无响应核验**：模型标记 `completed` 的界面交互动作若在 `240ms` 内产生局部像素反馈 (`hasAnyLocalizedFeedback`) 则 `0` 额外开销立即完成；若屏幕 `0` 像素变化，引擎自动触发 1 次携带 `⊕` 落点准星的闭环复核轮次。
- **周期震荡熔断器**：同时检测 Period-1 (`A → A → A`) 与 Period-2 (`A → B → A → B`) 无效循环并自动停机请求用户补充（豁免连续方向键与列表滚动）。
- **输入法免疫与全兼容事件合成**：文本输入采用带 `org.nspasteboard.TransientType` 标记的事务级剪贴板快照暂存 → `⌘V` → 原样恢复，彻底绕过中日韩拼音输入法预编辑框拦截；滚动合成完整触控板手势相位（`began → changed → ended`）与像素/行级双分量。

### 6. “平时不烦人、关键处必拦”安全护栏与非侵入灵动胶囊
- **顶部居中自动收缩胶囊 HUD**：无系统标题栏与红绿灯干扰；待机或展开输入时为 `546pt` 卡片，进入实时语音协作后自动收缩为 `436 × 40pt` 单行灵动胶囊，合成点击期间自动开启 `ignoresMouseEvents = true` 鼠标穿透。
- **分级安全策略 (`SafetyPolicy` + 动态空间复核)**：密码框硬拒绝读取与代填；支付、删除、外发与高危终端命令自动琥珀色高亮拦截；每个合成事件写入 `SkydiveSyntheticEventTag (0x534B5944)` 防自激，支持大幅物理移鼠让权与全局双击 `Esc` 紧急停机。

---

## 二、全链路实时数据流拓扑

```mermaid
flowchart TB
    Mic["AVAudioEngine 持续拾音"] --> Voice["VoiceStream<br/>自适应底噪 + 实词确认两段式抢占 + 流式 ASR"]
    Voice -->|"阶段1: ~45ms 起音 Freeze"| Gate["ActionGate 原子执行门控"]
    Voice -->|"阶段2: 抢占取消 + 说话期并行预采样"| Session["SessionController<br/>闭环状态机 · 防震荡熔断 · 全链路毫秒追踪"]

    MainDisp["Mac 主屏幕 (CGMainDisplayID)"] --> SCK["PrimaryScreenStream<br/>30fps 采集 (排除自身 PID) + 32x18 LumaSignature"]
    MainDisp --> AX["AXInspector Actor<br/>内容优先遍历 + Z-Order 遮挡剔除 + 副屏窗口归位"]
    SCK -->|"稀疏 AX 窗口双路并行"| Vision["VisionPerception (ANE)<br/>硬件级 ROI 中英布局识别 + IoU 空间去重"]

    SCK --> SoM["SoMAnnotator (CoreGraphics)<br/>#ID 胶囊 + 0..1000 边缘标尺 + ⊕ 落点准星"]
    AX --> SoM
    Vision --> SoM
    SoM --> Session

    Session <-->|"单帧 SoM + 紧凑无 null JSON / SSE 流式直出"| Router["ModelRouter<br/>DeepSeek V4.1 Flash · Codex · OpenAI WS · Claude · Gemini · Ollama"]
    Session --> Policy["SafetyPolicy + 动态空间复核<br/>常规自动放行 / 密码硬拒 / 支付·删除·发送必拦"]
    Policy --> Actuator["DesktopActuator Actor<br/>实时中心 CGEvent · 事务剪贴板输入 · 触控板手势相位滚轮"]
    Gate --> Actuator
    Actuator --> MainDisp

    Session --> Canopy["CanopyOverlay 穿透图层<br/>状态呼吸光边 · 轨迹波纹 · 框/圆/箭头视觉引导"]
    Session --> Debug["DebugPanelView (⌘D)<br/>分段耗时瀑布 · Prompt/Schema · 标注帧 · 流式 JSON"]
    Phys["用户物理键鼠 / 全局双击 Esc"] --> Arbiter["InputArbiter (过滤魔数签名)"]
    Arbiter -->|"物理接管 / 双击 Esc 0ms 急停"| Gate
    Arbiter --> Session
```

---

## 三、源码模块职责划分

| 目录 / 文件 | 核心职责 |
|---|---|
| `Sources/PlumeCore/Geometry.swift` | 主屏 `0..1000` 归一化几何、Quartz/AppKit 双向坐标映射、主屏严格钳制与副屏窗口归位计算 |
| `Sources/PlumeCore/Observation.swift` | `UIElementSnapshot` / `UIContextSnapshot`、2D CSG 可点击表面求解器 (`resolveCSGCandidates`)、`6×4` 主画布 `AXCoverage`、主窗与弹出子窗并集与投机 ROI 覆盖校验、`LumaSignature` 三态反馈检测 |
| `Sources/PlumeCore/Actions.swift` | Action-First 微批次动作协议 (`AgentStep` / `AgentTurnPlan`)、SSE 流式首步提取、图标尺度语义循环签名与状态感知微批次 `SafetyPolicy` |
| `Sources/PlumeCore/ControlGate.swift` | 单调撤销水位线 `ActionGate`、神经韵律端点与分层轮转 N-Best `TimeIndexedTranscriptAssembler`（零语言硬编码枚举词表） |
| `Sources/PlumeCore/TurnStateMachine.swift` | 单一事实来源轮次仲裁状态机、`TaskThread` 多轮澄清上下文、`GoalLedger` 死动作单轮硬门禁 (`forbiddenDeadActions`) 与 FIFO 退出漏斗 |
| `Sources/PlumeCore/PromptBuilder.swift` | 多供应商配置、前缀缓存友好型 Prompt 排序、连续执行步骤自动合并时间线 (`ConversationTimeline`) 与可扩展 `FROZEN CORE RULES` |
| `Sources/PlumePilot/ObservationHandleStore.swift` | 零 Actor 锁争用版本化句柄库、本机全量 `InstalledAppCatalog`、折行字形 `kAXBoundsForRange` 拆解、`AXUIElementCopyElementAtPosition` 命中归属校验与 `invoke_menu` 菜单直调 |
| `Sources/PlumePilot/ScreenStream.swift` | `ScreenCaptureKit` 30fps 主屏帧流（排除自身进程，`1344×756` 对齐 28×28 ViT Patch 网格）与按需编码 |
| `Sources/PlumePilot/AXInspector.swift` | 后台无障碍树遍历、自定义 `AXUnknown` 隐藏原生控件空间解盲、WindowServer Z-Order 遮挡剔除、非前台空间命中窗口恢复与副屏活动窗口归位 |
| `Sources/PlumePilot/VisionPerception.swift` | 稀疏 AX / `<canvas>` / 自绘外壳下的端侧 Apple Neural Engine 硬件 ROI 视觉检测与全字段无损融合 |
| `Sources/PlumePilot/WorldStateCache.swift` | 事件驱动因果世界状态热缓存：三路并行流水线（底图预栅格化 // 投机 Vision // AX 遍历）、投机 ROI `>=94%` 覆盖校验与单飞合并 |
| `Sources/PlumePilot/SoMAnnotator.swift` | 双阶段 CoreGraphics + CoreText 预栅格化渲染 `#ID` 标签框、`0..1000` 顶部/左侧刻度标尺与洋红色 `⊕` 上一拍落点准星 |
| `Sources/PlumePilot/VoiceStream.swift` / `DuplexVoiceCoordinator.swift` | `SpeechAnalyzer` / `SpeechTranscriber` + `SpeechDetector` 神经 VAD、实时跨模态场景热词刷新、默认稳态非全双工与可选实验性全双工协调器 |
| `Sources/PlumePilot/ModelRouter.swift` | DeepSeek V4.1 Flash 原生极速 SSE 流式引擎、OpenAI WebSocket、Claude、Gemini、Ollama 与钥匙串/`.env` 安全凭据读取 |
| `Sources/PlumePilot/CodexAppServer.swift` | 长驻 `codex app-server` JSON-RPC 守护进程管理、持久线程复用与 `turn/interrupt` |
| `Sources/PlumePilot/Actuator.swift` | 主屏硬件级 `CGEvent` 点击/拖拽、双层 IME 免疫输入（单行直接 UTF-16 Unicode 注入 + 多行串行事务剪贴板）、失焦单行框自愈点击与免菜单清空 |
| `Sources/PlumePilot/InputArbiter.swift` | `SkydiveSyntheticEventTag` 合成轨迹回声过滤、物理移鼠抢占仲裁与全局 `Esc` / 双击 `Esc` 监听 |
| `Sources/PlumePilot/SessionController.swift` | 感知→推理→护栏→SSE 首步流式并行执行→闭环核验主状态机与事务级时间线提交 |
| `Sources/PlumePilot/HUDViews.swift` / `Host.swift` | 无边框顶部灵动胶囊悬浮窗、全双工实验提醒开关、执行期鼠标穿透、全局快捷键 (`⌃⌥ Space` / `⌃⌥ .`) 与端到端 `--self-test` |
| `Sources/PlumePilot/CanopyOverlay.swift` | 主屏全屏鼠标穿透引导层（呼吸光边、虚拟点击波纹、框选/圆圈/箭头/标签标注） |
| `Sources/PlumePilot/DebugTrace.swift` / `DebugPanelView.swift` | 全链路毫秒级耗时拆解、模型完整输入/流式原始输出与 SoM 标注帧实时可视化调试看板 |
| `Sources/PlumeChecks/main.swift` | 85 项核心架构回归检查套件与 `FROZEN-A ~ FROZEN-H` 只增不减稳定性契约门禁 |

---

## 四、WebRTC 适用时机与后续演进边界 (TODO)

1. **HTTP/2 图文 SSE 模型（当前默认路径）不走本地/中转 WebRTC**：当推理服务端只提供 HTTP/2 `(Prompt + Image) -> SSE JSON` 接口（如 DeepSeek V4.1 Flash、Claude、Qwen-VL）时，本机单进程内存共享 + `WorldStateCache` + HTTP/2 多路并发投机流已是最低延迟链路；额外包装一层 WebRTC 音视频编解码与网关抽帧只会引入 `50–120 ms` 的纯额外开销。
2. **原生端到端实时音频模型（TODO: `RealtimeWebRTCClient`）**：仅当对接原生接收 RTP 音频/视频轨的端到端实时模型（如 OpenAI Realtime / GPT-Live SDP WebRTC 接口）时，引入 WebRTC 才能发挥真正价值——利用 `20ms` Opus UDP 音频直推启用服务端原生语义 VAD（彻底消除本地离线 ASR 同音字误差与静音等待），并通过 `DataChannel` 直接驱动本项目的 `#ID` Set-of-Mark 与 `DesktopActuator` 执行引擎。
