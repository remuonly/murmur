# Murmur — macOS 原生技术架构与实现蓝图（V1 终稿）

## 1. 技术选型与平台目标

- **目标平台**：macOS 14.0+（Sonoma 及以上，Apple Silicon 优先，兼容 Intel）。
- **核心技术栈**：**纯原生 Swift + SwiftUI + AppKit**（零 Electron、零 Python 桥接、零第三方重型运行时）。
  - 预期常驻内存：~30–50 MB；
  - 全局快捷键（`CGEventTap`）、无焦点毛玻璃悬浮窗（`NSPanel` + `NSVisualEffectView`）、底层低延迟采音重采样（`AVAudioEngine` + `AVAudioConverter`）、焦点追踪（`AXUIElement`）、原生 WebSocket（`URLSessionWebSocketTask`）、密钥安全存储（Keychain）全部一等原生支持。
- **网络策略**：原生 `URLSessionWebSocketTask` 自动遵循 macOS 系统代理 / TUN（设置页零网络代理配置项）。
- **引擎边界**：纯云端双实时引擎（`gemini-3.5-transcribe-live` & `gpt-live-transcribe`），**不预留离线本地 ASR 扩展槽，不串联第二段 LLM 润色链路**。

---

## 2. 总体系统架构与数据流

```text
┌─────────────────────┐      ┌────────────────────────────────────────┐
│    HotkeyManager    │─────▶│           DictationCoordinator         │
│ CGEventTap (Fn/Esc) │      │ 状态机 / 焦点快照 / 自然收尾窗 / 5m熔断   │
└─────────────────────┘      └─────┬──────────────┬──────────────┬────┘
                                   │              │              │
                  ┌────────────────▼──┐    ┌──────▼──────┐  ┌────▼────────────────┐
                  │AudioCaptureEngine │    │LiveEngine   │  │ FloatingCapsuleHUD  │
                  │AVAudioEngine      │───▶│Protocol     │  │ 无焦点毛玻璃 NSPanel │
                  │+ 0ms PreRollBuffer│PCM │├─GeminiLive │  │ 声波+实/灰字+羽化展开│
                  │+ AVAudioConverter │流  │└─OpenAILive │  └─────────────────────┘
                  │  (16kHz / 24kHz)  │    └──────┬──────┘
                  └───────────────────┘           │ TranscriptEvent
                                                  ▼
                          ┌───────────────────────────────────────────┐
                          │             DeliveryCoordinator           │
                          │ FocusTracker + TextInjector + Clipboard   │
                          │ (光标注入 / 切焦直入剪贴板 / 最新复制优先) │
                          └─────────────────────┬─────────────────────┘
                                                │
                                                ▼
                          ┌───────────────────────────────────────────┐
                          │        RecentVault & MenuBarPopover       │
                          │ 「刚才那段」+ 3条已交付 + 2个独立待核对槽   │
                          │ + 旧剪贴板快照恢复 + Keychain 密钥管理     │
                          └───────────────────────────────────────────┘
```

---

## 3. 核心状态机设计

```text
[Idle]
  │ Fn Down：
  │  1) 0ms 启动本地采音进 PreRollRingBuffer
  │  2) 采集起点焦点快照（App / Window / AXUIElement 哈希）决定初始去向（cursor vs clipboard）
  │  3) 异步建立当前选中引擎的 WebSocket 连接
  ▼
[ArmedOrListening]
  │ - 若 Fn 期间按下其他键（组合键）→ 立即静默取消 → [Idle]
  │ - 若 Fn ≤300ms 释放 → 锁定 Hands-Free；>300ms 释放 → 进入 [Finalizing]
  │ - 实时推送音频帧 + 渲染 interim(浅灰) / final(实色) + 监听焦点漂移
  │ - 若 Esc → 立即关闭连接、清空缓冲、不留痕 → [Idle]
  │ - 若免提达到 5 分钟安全熔断 → 自动转入 [Finalizing]
  ▼
[Finalizing]（关麦瞬间：声波收束，进入 0.5–1.5s 自然收敛观察窗）
  │ - 若观察窗内再次按 Fn → 拉回续说 → [ArmedOrListening]
  │ - 若尾句收敛完整 → [Delivering]
  │ - 若超过自然观察窗（如 1.5s）尾句仍未收敛或收音异常 → [NeedsReview]
  ▼
[NeedsReview]（胶囊原位停驻，底缘轻显「补一句 · 拷贝」，并写入独立待核对槽）
  │ - 点「补一句」→ 携带已有定稿文本新开会话续录
  │ - 点「拷贝」/ 关闭 → [Idle]
  ▼
[Delivering]
  │ - 再核验焦点 & 剪贴板 changeCount（防覆写用户更新的手动复制）
  │ - 路径 A（同焦点可写）：备份剪贴板 → 写入文本 → CGEvent Cmd+V → 180ms 还原 → 写入「刚才那段」→ 150ms 胶囊淡出
  │ - 路径 B（无焦点 / 已切焦）：备份旧剪贴板（供一次恢复）→ 写入文本 → 图标轻弹 ✓ 0.5s 淡出 → 写入「刚才那段」
  │ - 路径 C（用户刚手动更新了剪贴板）：不覆写剪贴板 → 写入「刚才那段」并轻示留存
  ▼
[Idle]（确保彻底关闭 WebSocket，不保留长会话上下文）
```

---

## 4. 关键子系统技术设计

### 4.1 `HotkeyManager`（对齐 Typeless `Fn` 键 + 防组合键误触）
- 使用 `CGEvent.tapCreate` 监听全局 `flagsChanged` 与 `keyDown` 事件（需要 Accessibility 权限）。
- **精确识别 `Fn`（`.maskSecondaryFn`）**：
  - 记录 `fnDownTimestamp` 与 `otherKeyPressedDuringFn` 标记；
  - 若按下 `Fn` 后出现任何非修饰键或功能键事件，立刻置 `otherKeyPressedDuringFn = true`，静默中止当前 Pre-roll 与建连，避免 `Fn+Delete`、`Fn+方向键`、`Fn+F1~F12` 误触发；
  - 松开 `Fn` 时若耗时 `> 300ms` 则视为 Push-to-Talk 结束；`≤ 300ms` 则切换至 Hands-Free（若已在 Hands-Free 则触发结束）。
- 监听 `keyCode == 53`（`Esc`）仅在 `Listening` / `Finalizing` 态生效并消费取消事件。

### 4.2 `AudioCaptureEngine`（0ms Pre-roll 环形缓冲 + 动态重采样）
- **0ms 防吞字机制**：
  - `AVAudioEngine` 提前完成基础初始化；按下 `Fn` 第 0ms 立即启动 `inputNode.installTap`，将音频实时写入线程安全的内存 **`PreRollRingBuffer`**（容量 ~3–5 秒，足以覆盖弱网握手时间）；
  - WebSocket 一旦收到 `setupComplete` / `session.updated`，立刻按顺序将缓冲中已录制的 PCM 帧 burst 推送出去，再切入实时流推送。
- **动态重采样**：
  - macOS 麦克风原采通常为 48kHz Float32；通过 `AVAudioConverter` 按当前激活引擎自动转为目标整数格式：
    - **Google Gemini**：`16,000 Hz` / `16-bit Signed Int PCM` / Mono（每 40–80ms 切一帧）；
    - **OpenAI**：`24,000 Hz` / `16-bit Signed Int PCM` / Mono（每 40–80ms 切一帧）。
- **声波驱动与设备热插拔**：
  - 实时在音频回调计算平滑 RMS 电平（~30–60Hz 节流输出给 HUD 声波）；
  - 监听 `NSNotification.Name.AVAudioEngineConfigurationChange`（如 AirPods 连接/断开），自动安全重置输入管线；若录制中发生硬件中断，向上抛出 `.audioInterrupted` 保护已转写稿件不丢失。

### 4.3 `LiveTranscriber` 双引擎协议适配器

定义极简统一的 Swift 协议（无离线抽象包袱）：
```swift
enum TranscriberEvent {
    case ready
    case interim(String)              // 浅灰动态预测文本
    case finalDelta(String)           // VERBATIM 增量定稿追加
    case finalReplaced(String)        // SMART 会话累计全量覆盖
    case tailComplete                 // 尾句已收敛完毕
    case error(TranscriberError)
}
```

#### Adapter A：`GeminiLiveClient`（默认主力）
- **模型**：`gemini-3.5-transcribe-live`
- **协议与端点**：Gemini Live API `v1beta` `BidiGenerateContent` WebSocket（通过 Header `x-goog-api-key` 认证，密钥取自 Keychain）。
- **音频输入**：`audio/pcm;rate=16000`（16-bit little-endian PCM，Base64 封装在 `realtimeInput.mediaChunks`）。
- **Setup 配置**：
  - `generationConfig.responseModalities = ["TEXT"]`
  - `inputAudioTranscription.mode = "VERBATIM"`（默认；用户手动切 SMART 时为 `"SMART"`）
- **事件映射**：
  - `serverContent.interimInputTranscription.text` → `.interim(text)`
  - `serverContent.inputTranscription.text`：
    - `VERBATIM` 模式 → `.finalDelta(text)`（客户端追加到定稿缓冲区）；
    - `SMART` 模式 → `.finalReplaced(text)`（**务必覆盖替换缓冲区**，避免重复拼接）。
- **结束收尾**：发送 `audioStreamEnd: true` 触发服务端收敛尾句，并在收尾完成后立即关闭 WebSocket（同时规避单条连接 10 分钟限制与长上下文 Token 滚雪球）。

#### Adapter B：`OpenAILiveClient`（手动切换备选）
- **模型**：`gpt-live-transcribe`
- **协议与端点**：`wss://api.openai.com/v1/realtime?intent=transcription`（URL **不带** `model` 参数，Bearer Token 取自 Keychain）。
- **音频输入**：`audio/pcm`、`24000` Hz、16-bit PCM Mono（Base64 帧通过 `input_audio_buffer.append` 推流）。
- **Session 初始化（`session.update`）**：
  ```json
  {
    "type": "session.update",
    "session": {
      "type": "transcription",
      "audio": {
        "input": {
          "format": { "type": "audio/pcm", "rate": 24000 },
          "transcription": { "model": "gpt-live-transcribe" },
          "turn_detection": null
        }
      }
    }
  }
  ```
  > 关键约束：`gpt-live-transcribe` 不支持服务端 VAD，`turn_detection` **必须为 `null`**，结束时由客户端显式发送 `input_audio_buffer.commit` 触发最终尾句收敛。
- **事件映射**：将实时流式 delta 映射至标准 `TranscriberEvent`，并在收敛完成后立即关闭 WebSocket。

### 4.4 `FloatingCapsuleHUD`（极简呼吸胶囊渲染）
- **窗口机制**：自定义 `NSPanel` 子类：
  - `styleMask`: `[.borderless, .nonactivatingPanel]`
  - `level`: `.floating`（确保高于常规窗口与全屏应用）
  - `collectionBehavior`: `[.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`
  - `isMovableByWindowBackground = true`（支持拖拽，松手后相对当前屏幕底缘持久化偏移量）
- **极简三层视觉**：
  - 背景：`NSVisualEffectView`（`.hudWindow` / `.popover` 材质，圆角连续曲线 `ContinuousCorner`）；
  - 常态主体：左侧 16px 声波视图（纯白/银灰；仅 SMART 模式微透星光紫/琥珀）+ 右侧文本视图（定稿实色 + `interim` 浅灰，超出 3 行自动启用顶部线性透明渐变遮罩 `Top Fade Mask`）；
  - 渐进交互：监听 `NSTrackingArea` 鼠标移入/移出与滚轮事件——鼠标悬停/上滑时丝滑动画向上扩高展示完整前文（底缘钉住不动），移出恢复紧凑态；
  - 异常/剪贴板极简元素：剪贴板去向仅显右侧极淡 SF Symbol `doc.on.clipboard`（完成轻弹为 `checkmark` 后淡出）；仅在 `NeedsReview` 态底缘滑出极简 `补一句` / `拷贝`。

### 4.5 `FocusTracker`、`TextInjector` 与剪贴板保护
- **起点与过程焦点快照**：
  - 通过 `NSWorkspace.shared.frontmostApplication` + `AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute)` 采集当前聚焦控件的 `AXRole`（判断是否可编辑输入，如 `AXTextField`、`AXTextArea`、`AXComboBox` 或含 `AXEditable` 的 WebArea）与窗口标识；
  - 监听 `NSWorkspace.didActivateApplicationNotification` 及低频焦点轮询（如每 250ms）：一旦焦点切换到其他 App、其他窗口或其他输入框，立刻将本次会话去向切换为 `.clipboard`（不可逆）；点击本 App 悬浮窗或在同一输入框内移动光标不触发切换。
- **最新复制优先权检测**：
  - 结束录音进入 `Finalizing` 瞬间记录 `NSPasteboard.general.changeCount`；
  - 准备写入剪贴板时再次比对 `changeCount`——若值已增加，说明用户在收尾期间手动 `⌘C` 了新内容，立即放弃覆盖剪贴板，改为写入「刚才那段」并轻提示。
- **无痕注入与备份**：
  - 完整备份 `NSPasteboard.general.pasteboardItems` 中所有 `NSPasteboard.PasteboardType` 的原始 `Data`（保留图片、文件 URL、RTF/HTML 等）；
  - 光标注入路径：写入纯文本 → `CGEvent` 发送虚拟 `⌘V` → 延迟 `180ms`（可适配慢响应 Electron 应用）恢复原剪贴板快照；
  - 直入剪贴板路径：写入纯文本，同时将旧剪贴板快照暂存内存供菜单栏「恢复上次拷贝」单次使用（下次 `changeCount` 变化即失效）。

### 4.6 `RecentVault` 与极简菜单栏设置
- **内存 + 轻量本机缓存（24h TTL）**：
  - 仅保留最近 **3 条已交付稿**（`delivered`）+ **2 条独立待核对稿**（`needsReview`），纯文本元数据（`id`, `createdAt`, `engine`, `mode`, `destination`, `text`），绝不存音频、绝不跨设备同步；
  - 菜单栏 Popover 首屏即「刚才那段」卡片（单击重拷、可展开全文），下方折叠「前几段」、独立「待核对」入口、引擎切换（Gemini / OpenAI）、Gemini 模式切换（原声 / SMART）、设置入口与一键清空。
- **Keychain 存储**：Google API Key 与 OpenAI API Key 全部通过 Security Framework 存入 macOS Keychain。
- **权限闭环**：设置窗内置实时检测「麦克风权限」与「辅助功能权限」，缺项提供直达对应系统设置面板的按钮。

---

## 5. 关键防守清单（Edge Cases）

1. **单次 5 分钟熔断**：免提模式默认 5 分钟自动触发收尾并交付，防止忘关空烧 API 额度，同时天然避开 Gemini Live 单条 WebSocket 10 分钟连接上限。
2. **连接必关原则**：每次会话无论交付、取消还是异常，均在退出前显式关闭 WebSocket，不保留跨次会话上下文。
3. **无静默切引擎**：任一引擎握手失败或报错时绝不偷偷切到另一家，明确告知错误并完整保护已有定稿文本进「待核对」槽。
4. **权限降级保底**：若未授予 Accessibility 权限导致无法模拟 `⌘V`，自动降级为写入剪贴板并提示，确保零丢稿。

---

## 6. 分阶段实施路线

### Phase 1｜极致核心 MVP（可日常主力使用）
- 初始化 Xcode / SwiftPM 原生 macOS 14+ 菜单栏工程（`Murmur.app`）；
- 实现 `HotkeyManager`（`Fn` 智能混合手势 + 防组合键误触 + `Esc` 取消）；
- 实现 `AudioCaptureEngine`（0ms Pre-roll 环形缓冲 + 16kHz/24kHz 动态重采样 + RMS 电平 + 热插拔）；
- 实现 `GeminiLiveClient`（`VERBATIM` / `SMART`）与 `OpenAILiveClient`（手动切换）；
- 实现极简 `FloatingCapsuleHUD`（呼吸声波 + 实/灰实时蹦字 + 顶部羽化 + 悬停展开 + 剪贴板微图标）；
- 实现 `FocusTracker` + `TextInjector`（光标无痕注入 / 无焦点与切焦直入剪贴板 / 最新复制优先权 / 0.5–1.5s 自然收尾窗与待核对兜底）；
- 实现菜单栏「刚才那段」+ 3+2 槽位 + 恢复上次剪贴板 + Keychain 设置与权限引导。

### Phase 2｜实测调优与精雕细琢
- 使用真实中英混说、含口癖与数字的授权语料对双引擎做首字延迟与 100% 还原度 AB 实测；
- 精细打磨弹簧动画曲线、多屏/全屏窗口层级、Electron/浏览器慢粘贴兼容性；
- 落地高影响关键字极淡点线与无焦点原位轻点候选纠偏（依赖双引擎置信/候选能力实测验证）。
