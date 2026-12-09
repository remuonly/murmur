# Murmur

Murmur 是面向 **macOS 26+（原生 Liquid Glass）** 的极简菜单栏实时听写工具。全界面以图标与流体动效替代冗余文案，严格绑定 **`Fn`** 键手势：按住说话、松手即入光标；轻点进入免提，再点结束；`Esc` 随时取消。

专注打透 Google Gemini Live（`gemini-3.5-transcribe-live`），支持 `VERBATIM` 原声直出与 `SMART` 智能整理，并在设置窗内提供密钥实时握手连通性校验。

## 构建与运行

需要 macOS 26+ 与 Swift 6.2+（Xcode 26/27 工具链）。运行以下命令将生成含定制液态玻璃图标的 `dist/Murmur.app`，签名并启动验证：

```sh
./script/build_and_run.sh --verify
```

重新生成应用图标（`script/AppIcon.icns`）：

```sh
swift script/generate_icon.swift script
```

## 项目结构

| 路径 | 职责 |
| --- | --- |
| `Sources/Murmur/App/` | 应用入口、动态菜单栏状态图标、类型安全听写状态机与全局协调 |
| `Sources/Murmur/Views/` | 液态玻璃悬浮胶囊、60fps 多频段流体声波、图标化菜单栏 Popover 与三栏设置窗 |
| `Sources/Murmur/Services/` | 麦克风设备管理与采音、Gemini Live 协议与连通性校验、现代应用焦点粘贴、剪贴板保护、Fn 键监听、微音效、开机自启与钥匙串 |
| `Sources/Murmur/Models/` | 类型安全状态枚举与本机 24h 草稿归档 |
| `Tests/MurmurTests/` | 热键防误触、剪贴板/焦点交付、流式协议与实时密钥校验测试 |
| `script/` | 应用图标生成、构建打包与 `Info.plist` |

## 测试

```sh
swift test -c release
```

可选 GUI 与预览渲染验证：

- `MURMUR_TEST_GUI=1 swift test -c release --filter "CapsuleInteractionTests|SettingsWindowTests"`
- `MURMUR_RENDER_PREVIEW=1 swift test --filter VisualPreviewTests`
- `MURMUR_GEMINI_FIXTURE=/path/to/16k_mono_pcm16.raw swift test -c release --filter GeminiIntegrationTests`
