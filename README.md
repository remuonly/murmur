# Murmur

> 跨应用的 macOS 原生实时原声语音输入工具。  
> 让正在形成中的思考，带着限定、犹豫和自我修正，以近乎零摩擦的呼吸感直达光标与剪贴板。

---

## 产品核心主张

大多数 AI 听写工具致力于替你“润色成工整的书面语”；**Murmur 选择相反的道路**：

- **100% 表达还原（Verbatim-First）**：口癖（嗯、呃、就是）、停顿、重复、中英混说与中途改口本身就承载着极高密度的真实上下文。Murmur 默认一字不删、不擅自替你做决定，仅在你需要写正式文稿时主动切换至 Gemini 原生 `SMART` 模式。
- **边说边实时蹦字，极简呼吸胶囊**：原生 macOS 无焦点毛玻璃胶囊，95% 的时间里只有微光声波与纯净文字（实色定稿 + 浅灰实时预测）——**0 按钮、0 教学 Tips、0 徽章、0 计时器**。
- **极致快速与丝滑体感**：纯原生 Swift + SwiftUI（macOS 14+），默认对齐 Typeless 的 `Fn` 智能混合手势（长按松手上屏 / 轻点免提），按下第 0 毫秒开启 Pre-roll 本地环形缓冲，彻底消除开口吞字。
- **可控双云端实时引擎**：原生接入 Google `gemini-3.5-transcribe-live` 与 OpenAI `gpt-live-transcribe`（直连官方 API，充分利用个人订阅附带的月度 API 额度），仅由用户手动切换，绝不做静默黑盒切换。

---

## 设计文档索引

| 文档 | 内容说明 |
| :--- | :--- |
| [docs/product-spec.md](docs/product-spec.md) | 完整产品定位、JTBD 核心洞察、交互与手势规格、呼吸胶囊极简视觉原则、焦点/剪贴板闭环、防丢稿「刚才那段」设计、关键字纠偏与三大高频场景分镜 |
| [docs/technical-architecture.md](docs/technical-architecture.md) | 纯原生 macOS（Swift / SwiftUI）系统架构、0ms Pre-roll 音频管线、双引擎实时 WebSocket 协议规范（16kHz vs 24kHz）、无焦点 `NSPanel` 渲染、剪贴板保护注入、防守清单与分阶段实施路线 |

---

## 当前状态

- **阶段**：产品体验规范与技术架构设计已定稿，准备进入 Phase 1 原生 macOS 工程搭建与核心链路实现。
