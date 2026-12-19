# PlumePilot — 系统架构与实时控制链路设计 (v0.6.0)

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

### 4. 两段式抗噪流式语音抢占 (Two-Stage ASR-Confirmed Barge-In)
- **阶段 1 — `~45ms` 起音本地门控冻结 (`Freeze`)**：自适应底噪边界器检测到有效起音瞬间同步锁定 `ActionGate.setFrozen(true)`，挂起本地尚未发出的点击/按键，但**暂不取消在途模型推理**。
- **阶段 2 — 实词确认抢占 vs. 杂音自愈**：仅当流式 ASR 解码出真实字词时才升级为正式打断（取消在途轮次 + 在用户说话期间并行预热最新画面与 AX/Vision 快照）；若 `450ms` 内无识别字词（如敲击键盘、放杯子、咳嗽），自动解冻无缝恢复执行。
- **口语交互鲁棒性**：内置句尾 `280ms` 呼吸冷却窗、纯语气词（`"啊/呃/嗯/um"`）过滤（保持原任务上下文不断裂）、短停顿中英混说后缀（如 `.py`）自动续接，以及 `"停 / 别动 / stop"` 本地 `0ms` 急停与 `"确认 / 取消"` 语音护栏审批。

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
| `Sources/PlumeCore/Observation.swift` | `UIElementSnapshot` / `UIContextSnapshot` 模型、零宽水印剥离、密码脱敏与 `32×18` `LumaSignature` 局部像素反馈检测 |
| `Sources/PlumeCore/Actions.swift` | 微批次动作协议 (`AgentStep` / `AgentTurnPlan`)、显式滚动方向归一化与客户端 `SafetyPolicy` 分级风险分类器 |
| `Sources/PlumeCore/ControlGate.swift` | 支持 `Freeze / Auto-Unfreeze / Interrupt` 的线程安全 `ActionGate`、自适应底噪 `VoiceBoundary`、语气词过滤与断句续接 |
| `Sources/PlumeCore/PromptBuilder.swift` | 多供应商配置、滚动事件时间线 (`ConversationTimeline`)、紧凑无 `null` JSON 协议与钉选主目标 Prompt 构建 |
| `Sources/PlumePilot/ScreenStream.swift` | `ScreenCaptureKit` 30fps 主屏帧流（排除自身进程）与按需 JPEG 编码 |
| `Sources/PlumePilot/AXInspector.swift` | 后台无障碍树双桶遍历、顶层右键菜单与标签页子按钮发现、WindowServer Z-Order 遮挡剔除与副屏活动窗口归位 |
| `Sources/PlumePilot/VisionPerception.swift` | 稀疏 AX / `<canvas>` 窗口下的端侧 Apple Neural Engine 硬件 ROI 视觉文本/按钮布局检测与 IoU 融合 |
| `Sources/PlumePilot/SoMAnnotator.swift` | CoreGraphics + CoreText 高速绘制 `#ID` 标签框、`0..1000` 顶部/左侧刻度标尺与洋红色 `⊕` 上一拍落点准星 |
| `Sources/PlumePilot/VoiceStream.swift` | `AVAudioEngine` 连续拾音、前导环形缓冲、实词确认两段式 Barge-In 与本机流式语音转写 |
| `Sources/PlumePilot/ModelRouter.swift` | DeepSeek V4.1 Flash 原生极速 SSE 流式引擎、OpenAI WebSocket、Claude、Gemini、Ollama 与钥匙串/`.env` 安全凭据读取 |
| `Sources/PlumePilot/CodexAppServer.swift` | 长驻 `codex app-server` JSON-RPC 守护进程管理、持久线程复用与 `turn/interrupt` |
| `Sources/PlumePilot/Actuator.swift` | 主屏硬件级 `CGEvent` 点击/拖拽、完整触控板手势相位平滑滚轮、IME 免疫事务级剪贴板文本输入与应用/URL 激活归位 |
| `Sources/PlumePilot/InputArbiter.swift` | `SkydiveSyntheticEventTag` 合成轨迹回声过滤、物理移鼠抢占仲裁与全局 `Esc` / 双击 `Esc` 监听 |
| `Sources/PlumePilot/SessionController.swift` | 感知→推理→护栏→执行→闭环核验主状态机、说话期双路并行预采样与周期震荡熔断器 |
| `Sources/PlumePilot/HUDViews.swift` / `Host.swift` | 无边框顶部灵动胶囊悬浮窗、执行期鼠标穿透、全局快捷键 (`⌃⌥ Space` / `⌃⌥ .`) 与权限引导面板 |
| `Sources/PlumePilot/CanopyOverlay.swift` | 主屏全屏鼠标穿透引导层（呼吸光边、虚拟点击波纹、框选/圆圈/箭头/标签标注） |
| `Sources/PlumePilot/DebugTrace.swift` / `DebugPanelView.swift` | 全链路毫秒级耗时拆解、模型完整输入/流式原始输出与 SoM 标注帧实时可视化调试看板 |
| `Sources/PlumeChecks/main.swift` | 40 项核心架构回归自检套件（几何钳制、副屏归位、帧差反馈、紧凑协议、安全护栏、门控抢占与语音边界） |
