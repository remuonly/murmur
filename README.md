# Murmur

Murmur 是面向 **macOS 14+** 的极简菜单栏实时口语听写工具。**零 Dock、零设置弹窗、零悬浮字幕干扰**——通过 `~/.config/murmur/config.json` 统一配置，直连 **Google Gemini Live** 与 **OpenAI Realtime** 语音转写 API，100% 忠实还原口语原貌。

严格绑定一根 **`Fn`** 键：

- **长按 `Fn`（>300ms）**：按住说话，松手即入光标；
- **轻点 `Fn`（≤300ms）**：进入免提听写，再轻点结束；
- **`Esc`**：随时取消，不污染光标与剪贴板。

## 为什么悬浮窗里不显示任何文字

长时间口语输出时，大脑正在一边组织思路、一边调整表达——悬浮窗里跳动的实时字幕会持续抢占注意力。

Murmur 的桌面唯一本体是一枚 **64 × 28 pt 无框点阵浮声指示器（Frameless Whisper · 4B）**——零边框、零玻璃外壳、零外光晕（仅 1.1 pt 紧贴接触阴影）、全状态同源：

- **听写中**：长按（PTT）为 3 颗对称哑光微点（`• • •`）随实时语音能量柔和呼吸；免提锁定切换为左侧哑光暖沙微条 + 右侧两颗声控微点（`▬ · ·`），余光一眼分辨且不刺眼；
- **松手收敛**：3 颗微点低对比度依次明暗接力（`· • ·`），静默等待云端定稿；
- **无焦点 / 无前台待复制（常驻不自动消失）**：当停录时确实无法上屏（无焦点、无前台或中途切窗），Murmur **绝不覆写系统剪贴板、不做任何 24h 静默保存**；左槽保留静默捕获微点（Hover 显暗陶红 `×` 可放弃），右槽浮现同尺度极细双页复制图标（`• [copy]`）。点击复制图标才写入剪贴板并闪 `✓` 淡出；随时按 `Esc`、点左槽 `×` 或再按 `Fn` 开新一轮听写均可直接放弃；
- **光标直贴完成**：可自然上屏的输入框（含原生 AppKit 与 Electron / Chromium / WebKit 富文本编辑器）贴字完成后闪现克制消色差 `✓` 轻盈消散，绝不误弹复制按钮；
- **无有效语音（零文字）**：绝不误报故障——纯静音直接静默消失，收到环境声/轻语但模型正常返回空文本时，收平为中性短横 `—` 轻淡消散（不响报错音、不标红、不写错误日志）；
- **待配置 vs 真故障**：缺 API Key / 配置写错 / 无麦克风权限显示三颗暖沙色空心微环 `○ ○ ○`（点击直达配置或权限设置）；真正 API / 网络 / 硬件故障才显示两侧浅点 + 中央暗陶红断斜线 `· / ·` 与双音提示，并在菜单栏首行保留 `⚠` 具体原因与 `~/Library/Logs/Murmur/murmur.log` 记录。

## 配置文件（`~/.config/murmur/config.json`）

应用内不设任何配置编辑界面，也无需手动点击重载。首次启动会自动创建 `0600` 权限的默认配置模板，并通过**目录 + 文件双监听 + `stat` 指纹自检**实现**真正全自动热重载**（完整兼容 vim / VS Code / Zed 原子替换保存、`echo >` / TextEdit / nano 原地覆写及软链接）：

```json
{
  "provider": "gemini",
  "gemini": {
    "api_key": "$GEMINI_API_KEY",
    "model": "gemini-transcribe-live-1",
    "base_url": ""
  },
  "openai": {
    "api_key": "$OPENAI_API_KEY",
    "model": "gpt-live-transcribe",
    "base_url": ""
  },
  "audio": {
    "input_device": "default",
    "sound_effects": true
  },
  "launch_at_login": false,
  "check_updates": true
}
```

- `api_key` 支持直接填写明文，也支持 `"$GEMINI_API_KEY"` / `"${OPENAI_API_KEY}"` 引用环境变量；
- `base_url` 留空走官方端点，填写 `https://` 或 `wss://` 可走自建代理 / 网关（`http://`/`ws://` 仅允许 `localhost` / `127.0.0.1` / `::1` 本地调试）；
- 旧版配置文件若显式写入了旧模型名（如 `gemini-3.5-transcribe-live`），升级后需手动将 `gemini.model` 改为 `gemini-transcribe-live-1` 或留空以跟随默认预设；
- `audio.input_device` 填 `"default"` 跟随系统默认，或直接填麦克风名称（大小写不敏感）/ CoreAudio UID；
- 所有可选字段均带默认预设，最短 4 行 JSON 即可运行。

## 双云端原生流式引擎（100% Verbatim）

| 引擎 | 默认预设模型 | 采样率 | 协议 |
| --- | --- | --- | --- |
| **Google** | `gemini-transcribe-live-1` | `16kHz Int16 Mono` | Gemini Live `BidiGenerateContent`（固定 `VERBATIM`） |
| **OpenAI** | `gpt-live-transcribe` | `24kHz Int16 Mono` | OpenAI Realtime Transcription（`turn_detection: null` + 显式 `commit`） |

## 持久代码签名、原地安装与版本更新

需要 macOS 14+ 与 Swift 6.2+ 工具链（原生 AppKit + CoreGraphics，零第三方依赖）。

```sh
# 1. 首次一次性生成持久本地代码签名证书（导入登录钥匙串，后续升级不再重置辅助功能/麦克风权限）
./script/setup_signing.sh

# 2. 构建原生架构二进制（默认本机 arm64，无 x86_64 弃用警告；需要通用包可设 MURMUR_UNIVERSAL=1）、持久签名、原子原地升级 /Applications/Murmur.app 并重启
./script/build_and_run.sh --install

# 3. 打包带 SHA-256 校验的 GitHub Release 压缩包（dist/Murmur-v<version>.zip）
./script/build_and_run.sh --release

# 4. 运行全量单元测试（Swift Testing）
swift test
```

- **权限永久保留原理**：`setup_signing.sh` 在登录钥匙串创建 10 年期 `"Murmur Code Signing"` 证书；`build_and_run.sh` 将应用的 Designated Requirement 固定绑定到 `(Bundle ID + 证书叶节点指纹)`（而非每次编译都会变化的 `cdhash`），配合 `/Applications/Murmur.app` 固定安装路径与 `renamex_np` 原子原地替换，升级版本后 macOS TCC 权限 100% 延续。
- **应用内更新**：菜单栏提供 `检查更新（v0.1.15）`，自动查询 GitHub Releases；下载后会校验 **SHA-256 + `codesign --strict` + 签名证书一致性**，确认不会破坏系统权限后再原地原子替换并自动重启。

可选验证：

- 渲染悬浮光学微刃各状态 Retina 预览图：`MURMUR_RENDER_PREVIEW=/tmp/murmur-preview swift test --filter CapsuleVisualTests`
- 真机线上 API 语音联调：`MURMUR_GEMINI_FIXTURE=/path/to/16k_mono_pcm16.raw swift test --filter ProviderConfigTests`（或 `MURMUR_OPENAI_FIXTURE` 对应 24kHz PCM16）

## 项目结构

| 路径 | 职责 |
| --- | --- |
| `Sources/Murmur/App/` | 纯只读原生菜单栏入口（`MurmurApp`）与 4 态极简听写引擎（`DictationEngine`） |
| `Sources/Murmur/Config/` | `~/.config/murmur/config.json` 解析、`$ENV_VAR` 展开、端点归一化与热重载监听（`ConfigStore`） |
| `Sources/Murmur/Audio/` | CoreAudio 设备匹配与 16kHz / 24kHz 动态重采样、零堆分配 RMS 能量采集 |
| `Sources/Murmur/Providers/` | 统一 `LiveTranscriber` 协议、`GeminiTranscriber` 与 `OpenAITranscriber`（纯流式无中间态 UI） |
| `Sources/Murmur/System/` | `CGEventTap` Fn/Esc 防误触监听、焦点无痕粘贴、剪贴板保护、开机自启、触感微音效与文件日志 |
| `Sources/Murmur/UI/` | 126 × 42 pt 方案 B 液态声波丝网与方案 B-4 弦桥未断 Gooey Split 悬浮胶囊（`CapsuleHUD`） |
| `Sources/Murmur/Models/` | 引擎预设、交付去向与状态机模型（零文本静默留存） |
| `Tests/MurmurTests/` | 热键手势、双引擎流式协议、JSON 配置热重载、焦点/剪贴板交付、空输入与故障区分、视窗视觉快照测试 |
