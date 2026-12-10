# Murmur — macOS 原生技术架构（V3 极简版）

## 1. 技术选型与约束

- **目标平台**：**macOS 14.0+（Sonoma 及以上）**，默认按本机原生架构构建（Apple Silicon `arm64`，消除 macOS 27 `x86_64` 弃用警告；设置 `MURMUR_UNIVERSAL=1` 可按需输出通用二进制）。
- **核心技术栈**：**纯原生 Swift 6（Swift 6.2 工具链）+ AppKit + CoreGraphics + AVFoundation**，零第三方依赖、零 Electron、零 SwiftUI 宏插件耦合。
- **渲染策略**：悬浮光学微刃采用原生 `NSVisualEffectView(.hudWindow)` + CoreGraphics 60fps 矢量绘制；菜单栏直接采用原生 `NSMenu`。
- **配置与网络**：`~/.config/murmur/config.json` 唯一事实来源（`0600` 权限模板 + 目录监听热重载）；原生 `URLSessionWebSocketTask` 纯流式上行（支持 `base_url` 自定义网关并自动跟随系统代理 / TUN）。

---

## 2. 模块拓扑

```text
Sources/Murmur/
├── App/
│   ├── MurmurApp.swift          // 纯只读原生 NSMenu 菜单栏入口（无 Dock、无 Popover、无设置 UI）
│   └── DictationEngine.swift    // 极简引擎：idle → listening → finalizing → delivering / awaitingCopy → feedback/notice
├── Config/
│   └── ConfigStore.swift        // ~/.config/murmur/config.json 解码、$ENV_VAR 展开、EndpointResolver、目录热重载
├── Models/
│   └── Models.swift             // TranscriberProvider / DeliveryDestination / NoticeSignal / DictationPhase（零静默留存）
├── Audio/
│   └── AudioCapture.swift       // CoreAudio 名称/UID 匹配 + AVAudioEngine + AVAudioConverter (16k/24k) + 零分配 RMS
├── Providers/
│   ├── Transcriber.swift        // 统一 LiveTranscriber 协议（ready / transcript / completed / error）
│   ├── GeminiTranscriber.swift  // Google Gemini Live (16kHz Int16 PCM, 固定 VERBATIM, 忽略 interim)
│   └── OpenAITranscriber.swift  // OpenAI Realtime Transcription (24kHz Int16 PCM, turn_detection: null, item_id 去重)
├── System/
│   ├── HotkeyMonitor.swift      // CGEventTap 全局监听 Fn / Esc（弱引用安全销毁）+ 地球键冲突检测
│   ├── FocusTracker.swift       // AXUIElement 焦点快照 + 密码框防护 + AXObserver + 现代编辑器粘贴
│   ├── ClipboardVault.swift     // 多类型 NSPasteboardItem 完整快照/恢复 + changeCount 竞争保护
│   ├── LaunchAtLogin.swift      // SMAppService.mainApp 开机自启（由 config.json 同步）
│   ├── SoundEffects.swift       // 程序合成零爆音触感 WAV 微音效
│   ├── AppUpdater.swift         // GitHub Releases SemVer 检查、SHA-256 + 签名一致性校验与原地原子热更新
│   └── MurmurLog.swift          // os.Logger + ~/Library/Logs/Murmur/murmur.log 滚动日志
└── UI/
    └── CapsuleHUD.swift         // 126 × 42 pt 方案 B 液态声波丝网（Harmonic Veil）+ 方案 B-4 弦桥未断（Tethered Silk）ease-in-out Gooey Split NSPanel
```

---

## 3. 核心状态机与数据流

```text
[idle]
  │ Fn Down (0ms):
  │  1) 校验 ConfigStore（配置无解析错、当前 Provider API Key 非空）与麦克风权限
  │     → 若缺项：进入 [notice(setup)]（暖沙金 !），点击直达配置/权限
  │  2) 采集 FocusSnapshot（确定 cursor / clipboard 初始去向）
  │  3) 启动 AudioCapture（16kHz/24kHz 动态重采样 + 单标量 RMS）写入 Pre-roll 队列
  │  4) 并发建立 WebSocket 握手（直连或 config.base_url 归一化地址）
  │  5) 95ms 后浮现 126 × 42 pt 方案 B 液态声波丝网光学毛玻璃胶囊（组合键提前取消则零闪烁）
  ▼
[listening]
  │ - 按住 Fn 期间按下任意其他键 → 静默取消 → [idle]
  │ - Fn ≤ 300ms 释放 → 锁定 handsFree（再点 Fn 结束，5m 安全熔断；Gemini 长免提每 ≥55s 在自然静音边界无感轮转全新零历史 WebSocket）
  │ - Fn > 300ms 释放 → [finalizing]
  │ - Esc → 立即断连清空，零痕迹 → [idle]
  │ - 焦点离开目标窗口 → 不可逆切为 clipboardRoute
  ▼
[finalizing]
  │ - 关闭麦克风，发送 audioStreamEnd / input_audio_buffer.commit
  │ - 观察窗内再按 Fn → OpenAI 复用暖连接 resumeAudio()，Gemini 强制断连新建零历史 WebSocket（已确认文本本地挂入 prefix）→ [listening]
  │ - 收到服务端 completed / generationComplete / turnComplete → 有字立即 [delivering]；无字则静音 [idle] / 有声无字 [empty]
  │ - 收到定稿无结束包 → 180–220ms 短收敛 → [delivering]
  │ - 最大 1.5s 超时 → 有字即交付，纯静音直接 [idle]，有声无字进入中性 [empty]（冷银 — 轻淡消散，绝不报错）
  │ - 连接超时 / API 异常 → 若有部分文本进入 [awaitingCopy] 交由用户手动复制，否则进入 [notice(.error)]（暗陶 × + 菜单栏持久 ⚠ + 日志）
  ▼
[delivering]
  │ - 核验焦点有效且 clipboard changeCount 未变（尊重用户最新手动 Cmd+C）
  │ - 同焦点可写（含 Web/DOM 富文本编辑器自动 .blindPaste）：备份剪贴板 → 写入文本 → CGEvent Cmd+V → 160–200ms 延迟还原 → [feedback(.cursor)]
  │ - 无焦点 / 无前台 / 已切窗 / 粘贴未校验通过 / 用户新复制：绝不覆写剪贴板、零静默落盘 → [awaitingCopy]
  ▼
[awaitingCopy]（常驻不自动消失 · 方案 B-4 弦桥未断 Tethered Silk ease-in-out Gooey Button Split）
  │ - 114pt 单体经解析凹弧液桥 ease-in-out 液态拉丝分裂为 84pt 汇流余波囊 + 12pt 发光丝弦桥 + 46pt 轻透复制珠
  │ - 点击右舱复制珠：此刻写入系统剪贴板 → 逆向 ease-in-out 液态融合 + 铂银 ✓ → [feedback(.clipboard)] → 淡出 → [idle]
  │ - 按 Esc / 点击左舱 Hover × / 再按 Fn 开启新一轮听写：直接销毁内存文本、零剪贴板触碰 → [idle] / 新会话
  ▼
[feedback] → 播放消色差收缩光丝 + 铂银 ✓ → 淡出 → [idle]（关闭 WebSocket）
```

---

## 4. 双云端流式协议适配器（路线 1）

两个 Provider 均只做**纯音频上行流 + 内存定稿累积**，对外统一收敛为 `.ready` / `.transcript(String)` / `.completed` / `.error(String)` 四个事件，不向 UI 传递任何中间态字幕：

### 4.1 `GeminiTranscriber`（Google）
- **默认端点**：`wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent`（可通过 `gemini.base_url` 覆盖）
- **认证**：HTTP Header `x-goog-api-key`
- **音频格式**：`audio/pcm;rate=16000`（16-bit Signed Int Little-Endian Mono，8s Pre-roll 上限 256KB）
- **Setup 与防上下文累积**：
  - `model = models/<model>`、`generationConfig.responseModalities = ["TEXT"]`、`inputAudioTranscription.mode = "VERBATIM"`；
  - 若用户改配通用对话型 Gemini Live 模型（非 `transcribe` 专用模型），自动追加 `generationConfig.maxOutputTokens = 1` 与静默 `systemInstruction`，彻底抑制模型对话回复进入会话上下文（专用 `gemini-3.5-transcribe-live` 不发送不支持的 `systemInstruction` 字段以免握手报错）；
  - 跨次听写与 `.finalizing` 续录均断开旧 WebSocket 新建零历史连接（已确认文本仅在客户端 `prefix` 拼接），超长免提录音超过 55s 且遇到 ≥1.6s 自然静音或尾部已确认时后台无缝轮转新连接，确保服务端上下文永不累积膨胀。
- **事件映射**：`setupComplete → .ready`、仅收集 `serverContent.inputTranscription.text` 累积为 `.transcript(full)`（彻底忽略 `interimInputTranscription` 与 `modelTurn`）、`endSent` 后收到 `generationComplete` 或 `turnComplete` 即触发 `.completed`
- **结束收尾**：发送 `realtimeInput.audioStreamEnd = true`

### 4.2 `OpenAITranscriber`（OpenAI）
- **默认端点**：`wss://api.openai.com/v1/realtime?intent=transcription`（可通过 `openai.base_url` 覆盖）
- **认证**：HTTP Header `Authorization: Bearer <key>`
- **音频格式**：`audio/pcm`、`24000` Hz（16-bit Signed Int Little-Endian Mono，8s Pre-roll 上限 384KB）
- **Session Update**：`session.type = "transcription"`、`turn_detection = null`、`audio.input.transcription.model = "<model>"`
- **事件映射**：`session.updated → .ready`、`delta` 与 `completed` 按 `item_id` 顺序去重合并 → `.transcript(joined)`，在 `endSent` 后收到 `completed` 触发 `.completed`
- **结束收尾**：发送 `{"type": "input_audio_buffer.commit"}`

---

## 5. 测试与打包验证

- 测试框架采用 Swift 原生 **Swift Testing**（`Testing`），仅安装 CommandLineTools 即可运行 `swift test`。
- 覆盖 5 个测试套件（34 个用例）：
  1. `HotkeyTests`：`Fn` 300ms 边界、系统组合键屏蔽、免提期间方向键保护、`Esc` 取消、5 分钟熔断、异常不锁死下次触发；
  2. `StreamingTests`：本地 `NWListener` Loopback WebSocket 实测 Gemini & OpenAI 双协议握手、推流、忽略 interim、断续帧序、去重与 Pre-roll 溢出；
  3. `DeliveryTests`：焦点匹配与密码框防护、切窗不可逆、最新复制优先权、多类型剪贴板备份还原、异常保底不丢稿、静音消失与空输入中性归零（不误报故障）、待配置 vs 真故障菜单栏隔离、24h 自动清理、微音效合法性；
  4. `CapsuleVisualTests`：108 × 36 pt 内嵌声学视窗零抢焦、零文本布局与全 8 状态 Retina PNG 快照渲染；
  5. `ProviderConfigTests`：`0600` 模板自动生成、极简 4 行 JSON 默认补全、`$ENV_VAR` / `${ENV_VAR}` 展开、非法 JSON 保留旧配置、原子保存热重载、`base_url` 端点归一化及可选真机联调入口。
