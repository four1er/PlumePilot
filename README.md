# PlumePilot

**面向 macOS 的原生开源实时桌面协作助手（Open-Source Skydive-Class Real-Time Desktop Co-Pilot）**

[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B-111827)](#五编译安装与配置指南)
[![Swift](https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138)](#二系统架构设计)
[![Release](https://img.shields.io/badge/Release-v0.9.0-2563EB)](https://github.com/four1er/PlumePilot/releases/tag/v0.9.0)
[![Latency](https://img.shields.io/badge/E2E%20Turn%20Latency-~660--930ms-10B981)](#四实测全链路性能表现)
[![Checks](https://img.shields.io/badge/PlumeChecks-101%20Passed%20(FROZEN--A~X)-059669)](#53-克隆与编译打包)
[![License](https://img.shields.io/badge/License-MIT-3B82F6)](LICENSE)

`PlumePilot` 是一款使用纯原生 **Swift 6（Strict Concurrency）** 从零构建的 macOS 实时多模态桌面协作应用：只需开启一次会话，助手即可持续听懂语音、实时观测主屏、融合系统无障碍树与端侧神经网络视觉理解界面、与你并肩操作电脑，并在任意时刻毫秒级响应开口打断、中途改口或物理键鼠接管。

项目坚持 **通用系统级架构（Zero Case-Specific Hacks）**：不针对任何特定应用或网页编写硬编码补丁，所有感知、定位、输入、滚轮与闭环纠偏均建立在操作系统窗口服务与视觉反馈不变量之上。

- 深度架构文档：[ARCHITECTURE.md](ARCHITECTURE.md) · 前期调研：[docs/RESEARCH.md](docs/RESEARCH.md)

---

## 目录

- [一、核心能力概览](#一核心能力概览)
- [二、系统架构设计](#二系统架构设计)
- [三、核心工程优化](#三核心工程优化)
- [四、实测全链路性能表现](#四实测全链路性能表现)
- [五、编译、安装与配置指南](#五编译安装与配置指南)
- [六、使用说明与全局快捷键](#六使用说明与全局快捷键)
- [七、WebRTC 传输边界与演进路线图](#七webrtc-传输边界与演进路线图)

---

## 一、核心能力概览

| 维度 | 核心能力说明 |
|---|---|
| **实时主屏感知** | `ScreenCaptureKit` 30fps 采集 Mac 主屏（`CGMainDisplayID`，本地 **`1344×756`**），系统合成层自动排除自身 HUD/标注（零视觉自污染），本地 `32×18` 亮度差分过滤时钟跳秒与光标闪烁；内置 **`30s` / `560` 变化帧（`960` 总条目）** 零拷贝 CoW 环形缓冲 |
| **混合双模感知** | **原生/Web/IDE 窗口**：内容优先遍历 + WindowServer 实时 Z-Order 遮挡剔除 + `AXUnknown` 自定义控件解盲；<br/>**自绘/无 AX 窗口**（Qt / DirectUI / Flutter / `<canvas>` / WebGL / 游戏）：并行调用 **Apple Neural Engine (`Vision`)** 硬件 ROI OCR（含 `.sparseInterior` 稀疏画布兜底）与 IoU 空间去重 |
| **三通道高精度定位** | 统一 `ClickChannel` 抽象：`AXUIElement`（2D CSG 最大净空表面求解 + 命中归属验证 + `invoke_menu`）→ `Vision OCR` → 高清 ROI 放大点击；上传帧按 `28×28` ViT Patch 对齐至 **`1064×588`**，叠加 `0..1000` 归一化边缘刻度尺与上一拍 `⊕` 落点准星 |
| **30fps 时序追踪与安全门禁** | `TemporalObserver` 基于按 X 分带的 **2×2 正则化 Lucas-Kanade 光流**区分纵向抬升与横向/弧线交换，结合双尺度模板追踪与清洁静置帧 `±18px` 重锚定锁定高速动态目标终态；`TemporalEpistemicGate` 硬拦截自动观测轮次的盲点误点击 |
| **流式神经语音与纠偏** | macOS 26+ 原生 **`SpeechAnalyzer` / `SpeechDetector`**（兼容 `SFSpeechRecognizer`），注入主屏控件词与全量本机应用热词，经 `EntityGrounder` 完成跨模态音似/热词锚定；**默认高稳态非全双工模式**（零无效投机请求），支持手动切换实验性全双工 |
| **真实多轮记忆与闭环执行** | 原生多轮 `messages[]` 对话（仅 `N - 1` 轮保留 `672×378` 缩略图），读写工具分离并回传不可变动作回执与 `UIElementDelta` 前后差分；单行 `<=160` UTF-16 字符直发硬件 Unicode 事件，多行/长文本走事务剪贴板还原；触控板手势相位平滑滚轮 |
| **冻结核心与非侵入 UI** | `TurnStateMachine` 管理死动作禁令与 `LOOP_GUARD`（动态观测周期后自动复位），由 **101 项 `PlumeChecks`（`FROZEN-A ~ FROZEN-X`）** 守护；语音会话下自动收缩为 `436×40pt` 顶部灵动胶囊（执行期穿透），密码框硬拒绝、高危操作必拦、双击 `Esc` 0ms 急停 |
| **多后端与调试看板** | 默认接入 **DeepSeek V4.1 Flash（`deepseek-flash` SSE）**，同时支持 Codex 持久守护进程、OpenAI Responses WS、Anthropic Claude、Google Gemini、Ollama 本地模型及任意 OpenAI 兼容端点；内置 `⌘D` 全链路耗时与 Trace 看板 |

---

## 二、系统架构设计

### 2.1 全链路数据流与控制闭环

```mermaid
flowchart TB
    subgraph Input["1. 输入与实时采集"]
        Mic["AVAudioEngine 持续拾音"] --> Voice["VoiceStream (SpeechAnalyzer / 实词打断 / EntityGrounder)"]
        Display["Mac 主屏 (CGMainDisplayID)"] --> SCK["PrimaryScreenStream (30fps / 32x18 差分 / 30s CoW 环缓冲)"]
        Phys["物理键鼠 / 双击 Esc"] --> Arbiter["InputArbiter (过滤合成魔数事件)"]
    end

    subgraph Perception["2. 混合感知与时序引擎"]
        AX["AXInspector (Z-Order 遮挡剔除 / 2D CSG)"]
        Vision["VisionPerception (ANE ROI / .sparseInterior OCR)"]
        Cache["WorldStateCache + ClickChannel (版本化 #ID 句柄)"]
        SoM["SoMAnnotator (1064x588 / #ID / 刻度尺 / 准星)"]
        Temporal["TemporalObserver (2x2 Lucas-Kanade 光流 / 双尺度追踪)"]
    end

    subgraph Brain["3. 编排、记忆与推理"]
        Session["SessionController (多轮 messages / UIElementDelta / AUTO_REARM)"]
        SM["TurnStateMachine (死动作 / LOOP_GUARD / 周期复位)"]
        Router["ModelRouter (DeepSeek SSE 早停 / Codex / OpenAI WS / Claude / Gemini / Ollama)"]
    end

    subgraph Exec["4. 安全门控与桌面执行"]
        Policy["SafetyPolicy (常规放行 / 密码硬拒 / 高危必拦)"]
        Epistemic["TemporalEpistemicGate (盲点误点硬拦截)"]
        Gate["ActionGate (原子执行与抢占门控)"]
        Actuator["DesktopActuator (CGEvent / 事务剪贴板 / 手势滚轮)"]
        HUD["灵动胶囊 HUD + CanopyOverlay (执行期穿透)"]
        Debug["DebugPanelView (Cmd+D 全链路 Trace)"]
    end

    Display --> AX
    SCK --> Vision
    SCK --> Temporal
    AX --> Cache
    Vision --> Cache
    Cache --> SoM
    SoM -->|"当前帧 + 控件表"| Session
    Temporal -->|"因果水位线 / 终态轨迹"| Session
    Voice -->|"ASR 文本 / 跨模态纠偏"| Session
    Session <--> SM
    Session <-->|"1064x588 单帧 + N-1 缩略图 / 流式 JSON"| Router
    Session --> Policy
    Session --> Epistemic
    Temporal --> Epistemic
    Policy --> Gate
    Epistemic --> Gate
    Voice -->|"阶段1 Freeze / 急停词"| Gate
    Arbiter -->|"0ms 急停 / 接管让权"| Gate
    Gate --> Actuator
    Gate --> HUD
    Actuator -->|"驱动主屏动作"| Display
    Session --> Debug
```

### 2.2 关键架构边界

1. **主屏隔离准则（Primary-Display Invariant）**
   多显示器环境下，`PlumePilot` 严格只采集与操作 **Mac 主屏幕（`CGMainDisplayID`）**，所有合成指针硬钳制在主屏安全矩形内。仅当用户明确调用 `open_app` / `open_url` 切换到位于副屏的应用时，才将**这一个活动窗口**平移至主屏工作区；副屏其他窗口原封不动，且滚动/快捷键/输入前自动校验目标窗口焦点防串扰。
2. **`PlumeCore` 与 `PlumePilot` 双层解耦**
   - **`PlumeCore`（零 AppKit 依赖）**：几何与坐标变换（`Geometry.swift`）、2D CSG 与空间算子（`Observation.swift`）、三通道点击与 `EntityGrounder`（`ClickChannel.swift`）、动作与状态感知护栏（`Actions.swift`）、Lucas-Kanade 时序追踪与 `TemporalEpistemicGate`（`TemporalObservation.swift`）、单调撤销门控与 N-Best 语音组装（`ControlGate.swift`）、确定性状态机（`TurnStateMachine.swift`）及提示词构建（`PromptBuilder.swift`）。
   - **`PlumePilot`（macOS 原生宿主）**：`ScreenStream`、`ObservationHandleStore`、`WorldStateCache`、`AXInspector`、`VisionPerception`、`TemporalObserver`、`SoMAnnotator`、`VoiceStream` / `DuplexVoiceCoordinator`、`ModelRouter`、`Actuator`、`InputArbiter`、`HUDViews`、`CanopyOverlay`、`DebugPanelView`。

### 2.3 仓库目录结构

```text
PlumePilot/
├── .github/workflows/release.yml  # macOS arm64 自动回归检查与 .dmg/.zip Release 流水线
├── Package.swift                  # Swift 6.0 包定义 (PlumeCore / PlumePilot / PlumeChecks)
├── ARCHITECTURE.md                # 系统架构与实时控制链路详述
├── Resources/Info.plist           # 应用包配置与 TCC 权限说明 (dev.plumepilot.mac)
├── Sources/
│   ├── PlumeCore/                 # 零 AppKit 核心域（几何、CSG、ClickChannel、时序追踪、护栏、状态机、Prompt）
│   ├── PlumePilot/                # macOS 原生实时引擎（采集、感知、SoM、语音、路由、执行、HUD、调试）
│   └── PlumeChecks/               # 101 项架构与 FROZEN-A ~ FROZEN-X 稳定性契约检查套件
├── docs/RESEARCH.md               # OpenAI Skydive 机制考证与同类开源工作对比
└── scripts/                       # build-app.sh 编译签名打包 & icon.swift 矢量图标生成
```

---

## 三、核心工程优化

围绕真实桌面轨迹中的**端到端延迟、自绘失明、坐标偏移、输入法冲突、多轮上下文失忆、环境杂音误打断与高速动态场景丢失**，落地了 8 项通用系统级优化：

### 1. 推理链路极速瘦身与协议容错
- **热连接 SSE + 紧凑无 `null` JSON**：会话启动即并行预热 TLS，默认对接 **`deepseek-flash`**（`thinking: disabled`）并省略一切空选填键，单轮输出压至 `~25–35 tokens`。
- **增量括号平衡早停与空响应回退**：SSE 流检测到完整 JSON 对象闭合即刻截断，消除尾部冗余吐字；上游在 `effort != .none` 下偶发返回空内容时自动以 `ReasoningEffort.none` 回退重试一次，快速结构化续步保持 `.none` 推理深度以维持亚秒级 TTFT。

### 2. 真实多轮 `messages[]` 记忆与语义动作回执（`v0.9`）
- **Option-A 视觉锚点保留**：维护真实多轮 `messages[]` 对话，仅上一轮（`N - 1`）保留 `672×378` 轻量缩略图，更早历史自动剥离图像，既保留因果视觉连贯性又防止 Token 膨胀。
- **读写分离与 `UIElementDelta`**：区分只读探测与写操作，动作执行后回传不可变语义回执与前后控件差分（新增/消失/状态变化），避免开环瞎猜；单行框（含单行 `<textarea rows="1">`）支持 `clearFirst` 清空重输。

### 3. 30fps 因果时序观测与认知安全门禁（`v0.9`）
- **30s 零拷贝 CoW 环形缓冲 + 因果水位线**：`PrimaryScreenStream` 保留最近 `30s` / `560` 变化帧（静止帧零拷贝共享不挤占预算），配合单调递增 `causalEpisodeFloorMs` 杜绝跨轮次误读旧帧。
- **2×2 正则化 Lucas-Kanade 光流相位分割**：按 X 分带估计二维位移 `(vx, vy)`，精确区分纯纵向抬升与横向/弧线交换；结合双尺度模板追踪与清洁静置帧 `±18px` 重锚定，避免目标外观瞬时污染或跳到同色标题栏。
- **单局即停 vs `AUTO_REARM` + `TemporalEpistemicGate`**：默认“帮我玩一局”赢/输 1 次即停；显式 `"watch": true` 或开启 HUD 连续模式时以 `0ms` `AUTO_REARM` 衔接下一局。自动观测轮次硬拦截未获追踪确认的盲点误点击；动态周期结束后调用 `resetLoopHistoryForNewObservedCycle()`，消除连续同位获胜误触 `LOOP_GUARD`。

### 4. 混合双模感知与 WindowServer Z-Order 遮挡剔除
- `AXInspector` 结合 `CGWindowListCopyWindowInfo` 实时层级剔除被遮挡的底层“幽灵控件”，支持右键 `AXMenu`、标签页内嵌关闭按钮、树形列表行与 `AXHelp` 提示提取。
- 自绘/稀疏 AX 窗口（Qt / DirectUI / Flutter / `<canvas>` / 游戏）自动并行启用端侧 ANE `VisionPerception` 硬件 `regionOfInterest` 与 `.sparseInterior` 内部稀疏 OCR，杜绝背景文字串入并集 `#ID`。

### 5. `28×28` Patch 对齐、`0..1000` 刻度尺与 `⊕` 落点准星
- 本地 `ScreenCaptureKit` 维持 `1344×756` 供端侧 OCR，云端 SoM 编码图缩放对齐至 **`1064×588`**（`38×21` 个 `28×28` ViT Patch，无边缘补零浪费，节省约 33% 视觉 Token）。
- 全链路统一 `0..1000 × 0..1000` 归一化坐标，顶/左边缘绘制刻度标尺辅助无 `#ID` 区域定位，并在下一帧标记上一拍真实落点 `⊕` 准星，提供直观的视觉纠偏反馈。

### 6. 双层 IME 免疫文本输入与触控板手势滚轮
- **双层文本注入**：单行文本（`<=160` UTF-16 字符且无换行）直接派发硬件 UTF-16 Unicode 字符流（不触碰剪贴板、不拆代理对、绕过中文输入法预编辑）；多行或长文本走串行化事务剪贴板（写入瞬态标记 → `⌘V` → 无感还原）。
- **实时中心点击与平滑滚轮**：解析实时 `AXBounds` 中心后派发硬件级 `CGEvent`；滚轮显式指定方向并发送完整 `kCGScrollPhaseBegan → Changed → Ended` 触控板手势相位。

### 7. 默认稳态非全双工 + 实验性全双工可选
- **默认稳态非全双工模式**：消除无效投机请求与并听断句串扰；实词确认两段式打断（纯环境杂音自动解冻），并结合 `EntityGrounder` 把主屏热词与本机应用词表做跨模态音似锚定。
- **可选实验性全双工**：在设置中手动切换后启用 `WorldStateCache` 预热、`180ms` 微停顿投机预推理与句内可逆动作分句流水线（切换时会提示实验态风险）。

### 8. 引擎级闭环核验与无感穿透 HUD
- `status: "completed"` 后 `240ms` 内通过 `LumaSignature.hasAnyLocalizedFeedback` 校验局部变化；完全 `0` 变化时自动触发复核，杜绝空步谎报完成。
- 顶部灵动胶囊在执行合成动作期间自动开启 `ignoresMouseEvents = true` 鼠标穿透，不遮挡屏幕顶部标签栏操作。

---

## 四、实测全链路性能表现

测试环境：**Apple Silicon Mac（主屏 `1920×1080`，本地采集 `1344×756`，云端编码 `1064×588`，默认 `DeepSeek V4.1 Flash` SSE、`thinking: disabled`）**：

### 4.1 单轮全链路分段耗时

| 链路阶段 | 实测耗时 | 说明 |
|---|---:|---|
| 语音静音端点 → 最终 ASR 收敛 | `24 – 67 ms` | 说话期间实时流式转写，静音判定后极速收敛 |
| 主屏快照 + SoM / 标尺 / 准星编码 | `5 – 15 ms` | CoreGraphics + CoreText 渲染与 JPEG 编码 |
| AX + ANE Vision 感知（语音期预热） | **`0 ms` 额外等待** | 说话期间后台并行完成（未预热续步约 `150 – 270 ms`） |
| 模型首字延迟（TTFT） | `220 – 573 ms` | 快速结构化续步实测 `220–573ms`（常规热连接 `~272–515ms`） |
| 流式 JSON 生成 | `95 – 175 ms` | 紧凑无 `null` 协议，配合括号平衡早停 |
| 模型推理总计 | **`470 – 675 ms`** | `TTFT + Stream Generation` |
| 安全门控 + 桌面动作执行 | `69 – 260 ms` | 快捷键 `~69ms`、点击 `~105–150ms`、滚动/输入 `~140–260ms` |
| **说完话 → 桌面动作完成总耗时** | **`660 – 930 ms`** | **稳定进入亚秒级实时闭环** |

### 4.2 基线 vs 当前版本对比

| 指标 | 初版基线（冷进程 + 双图 + 冗余 Schema） | `v0.9.0`（热连接 SSE + 单帧 SoM + 时序追踪） | 变化 |
|---|---:|---:|---|
| 模型推理总耗时 | `~5,800 – 6,500 ms` | **`470 – 675 ms`** | **~10× 更快** |
| 端到端单轮耗时 | `~6,800+ ms` | **`660 – 930 ms`** | **~8× 更快** |
| 自绘/无 AX 窗口可用 `#ID` | `0 – 1`（盲猜偏移） | **`20 – 65+` 个视觉融合 `#ID`** | 零偏移命中 |
| 高速动态追踪与防误点 | 不支持 | **30s CoW + Lucas-Kanade + 认知门禁** | 多局闭环通过 |

---

## 五、编译、安装与配置指南

### 5.1 直接下载预编译安装包

前往 [GitHub Releases](https://github.com/four1er/PlumePilot/releases) 下载 `v0.9.0`（同时保留 `v0.6.0` / `v0.8.0` 供并列对比）：

```bash
# CI 构建包为开源 Ad-hoc 签名，首次启动前清除下载隔离属性即可
xattr -cr /Applications/PlumePilot.app
open /Applications/PlumePilot.app --args --debug
```

### 5.2 编译环境要求

- **macOS 14.0 Sonoma+**（Apple Silicon 推荐；macOS 26+ 自动启用原生 `SpeechAnalyzer` / `SpeechDetector`）
- **Swift 6.0+**（Xcode 16/26+ 或 Command Line Tools）

### 5.3 克隆与编译打包

```bash
git clone https://github.com/four1er/PlumePilot.git
cd PlumePilot

swift run PlumeChecks                                     # 101 项回归检查（加 -c release 更快）
./scripts/build-app.sh                                    # 编译并打包 dist/PlumePilot.app
./dist/PlumePilot.app/Contents/MacOS/PlumePilot --self-test
```

> **本地高频调试提示**：在「钥匙串访问」创建自签名代码签名证书 `OpenSkydive Local Dev` 后，使用 `SIGN_IDENTITY="OpenSkydive Local Dev" ./scripts/build-app.sh`，重打包后可持久保留屏幕录制与辅助功能 TCC 授权。

### 5.4 模型供应商与 API Key 配置

在应用设置（`⌘,`）保存至系统钥匙串（推荐），或通过环境变量 / `~/.env` 自动读取（日志与转储绝不泄露密钥）：

| 供应商 | 推荐模型 | 环境变量 (`~/.env`) | 默认端点 / 说明 |
|---|---|---|---|
| **DeepSeek (V4.1 Flash)** *(默认)* | `deepseek-flash` | `DEEPSEEK_API_KEY` | `https://api.deepseek.com`（极速 SSE，默认关闭 thinking） |
| **Codex 账户（持久会话）** | `gpt-6.1-terra` | 无需 API Key | 复用本机 `codex app-server` |
| **OpenAI API (Responses WS)** | `gpt-6.1-terra` | `OPENAI_API_KEY` | `https://api.openai.com/v1`（持久 WebSocket） |
| **Anthropic Claude** | `claude-sonnet-4-5` | `ANTHROPIC_API_KEY` | `https://api.anthropic.com/v1` |
| **Google Gemini** | `gemini-2.5-flash` | `GEMINI_API_KEY` | `https://generativelanguage.googleapis.com/v1beta` |
| **OpenAI 兼容接口** | `openai/gpt-4.1` | `OPENAI_COMPATIBLE_API_KEY` | OpenRouter / Qwen / vLLM 等 |
| **Ollama 本地模型** | `qwen3-vl:8b` | 无需 API Key | `http://127.0.0.1:11434`（离线本地视觉） |

### 5.5 首次运行系统权限

在设置页一键检查并授予：**屏幕录制**、**辅助功能**，以及实时语音协作所需的 **麦克风** 与 **语音识别** 权限。

---

## 六、使用说明与全局快捷键

### 6.1 三种协作模式

- **实时协作（默认）**：常规操作全自动执行；密码框硬拒绝读取/代填；支付、删除、外发与高危命令（如 `rm -rf`、`sudo`）琥珀框必拦，可点击放行或语音说 **“确认 / 取消”**。
- **逐次确认**：每步执行前高亮预览目标并等待确认。
- **仅视觉引导**：绝不注入鼠标/键盘事件，仅通过 `CanopyOverlay` 画框、圆圈与箭头引导操作。

### 6.2 灵动胶囊与快捷操作

开启 `🎙 开启实时协作` 后顶部面板自动收缩为 `436×40pt` 单行灵动胶囊；点击 `⌨️` 或按 `⌃⌥ Space` 可随时临时切回文字输入。

| 快捷键 / 交互 | 功能说明 |
|---|---|
| `⌃⌥ Space` | 全局唤出/隐藏悬浮舱，或在胶囊态下展开文字输入框 |
| **连按两次 `Esc`** / `⌃⌥ .` | 最高优先级 `0ms` 全局急停并清空屏幕标注 |
| 单按 `Esc` | 清除引导标注，或取消当前待确认的高危动作 |
| 语音 **“停 / 停一下 / 别动 / 取消 / Stop”** | 本地 `0ms` 急停（不经过云端往返） |
| 语音 **“确认 / 允许 / 继续 / Yes”** | 放行高危拦截步骤 |
| **大幅移动物理鼠标（`>210pt`）** | 物理接管并立即中止当前自动化轮次 |
| `⌘D`（激活窗口时）或点击 `🐞` | 打开全链路调试面板（最近轮次以 `0600` 权限落盘至 `~/.plumepilot/latest-debug-trace.md`） |

---

## 七、WebRTC 传输边界与演进路线图

- **何时不该上 WebRTC**：对 `DeepSeek V4.1 Flash` / `Claude` / `Qwen-VL` 这类 HTTP/2 SSE 图文模型，本地采集帧与音频本就在同一进程内存（零序列化），强行套壳 WebRTC（H.264/Opus 编解码 + Jitter Buffer + 抽帧网关）只会增加 `50–120ms` 负优化延迟。
- **何时值得引入 WebRTC**：当后端原生暴露实时音视频流与服务端语义 VAD（如 OpenAI Realtime / GPT-Live）时，Opus RTP/UDP + SCTP DataChannel 可直接消灭本地 ASR 同音损耗与弱网队头阻塞。

**Roadmap TODO**
- [ ] **可选原生 WebRTC Realtime Provider**：接入音频轨 + DataChannel 工具通道，复用现有 `#ID` Set-of-Mark 与 `WorldStateCache` 底座。
- [ ] **实验性全双工稳态化**：收敛并听断句与投机命中率，成熟后替代默认非全双工路径。
- [ ] **跨应用语义桥与工作流记忆**：在统一 `ClickChannel` 下可选接入 `.semanticBridge`（如 Chromium/Electron CDP）与通用偏好记忆。

---

## License

本项目基于 [MIT License](LICENSE) 开源。
