import AVFoundation
import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
  case trigger
  case audio
  case engine

  var id: String { rawValue }

  var symbol: String {
    switch self {
    case .trigger: "globe"
    case .audio: "waveform.and.mic"
    case .engine: "sparkles"
    }
  }

  var title: String {
    switch self {
    case .trigger: "触发与手势"
    case .audio: "声音与权限"
    case .engine: "转写引擎"
    }
  }

  var shortcutKey: KeyEquivalent {
    switch self {
    case .trigger: "1"
    case .audio: "2"
    case .engine: "3"
    }
  }
}

struct SettingsView: View {
  @ObservedObject var state: Coordinator
  @Binding var selectedTab: SettingsTab

  @State private var apiKeyInput = ""
  @State private var replacingKey = false
  @State private var verifying = false
  @State private var verifyLatencyMS: Int?
  @State private var verifyError: String?
  @State private var launchAtLogin = LaunchAtLogin.isEnabled
  @State private var resetConfirmed = false
  @Environment(\.colorScheme) private var colorScheme

  private var selectionBinding: Binding<SettingsTab?> {
    Binding(
      get: { selectedTab },
      set: { if let tab = $0 { selectedTab = tab } }
    )
  }

  var body: some View {
    NavigationSplitView(columnVisibility: .constant(.all)) {
      sidebar
        .navigationSplitViewColumnWidth(196)
        .toolbar(removing: .sidebarToggle)
    } detail: {
      detailStage
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .navigationSplitViewStyle(.balanced)
    .frame(width: 720, height: 544)
    .background {
      // Hidden ⌘1 / ⌘2 / ⌘3 tab accelerators
      HStack(spacing: 0) {
        ForEach(SettingsTab.allCases) { tab in
          Button(tab.title) {
            selectedTab = tab
          }
          .keyboardShortcut(tab.shortcutKey, modifiers: .command)
        }
      }
      .frame(width: 0, height: 0)
      .opacity(0)
      .accessibilityHidden(true)
    }
    .onAppear {
      state.refreshSystemState()
      state.refreshAudioDevices()
      launchAtLogin = LaunchAtLogin.isEnabled
      syncTabSideEffects()
    }
    .onChange(of: selectedTab) { _, _ in
      syncTabSideEffects()
    }
    .onChange(of: state.fnPhysicallyDown) { _, isDown in
      if isDown && selectedTab == .trigger {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
      }
    }
    .onDisappear {
      state.settingsFnTestActive = false
      state.stopMicMonitor()
    }
  }

  private func syncTabSideEffects() {
    state.settingsFnTestActive = (selectedTab == .trigger)
    if selectedTab == .audio {
      state.refreshAudioDevices()
      state.startMicMonitor()
    } else {
      state.stopMicMonitor()
    }
  }

  // MARK: - Native macOS 26 Floating Liquid Glass Sidebar
  private var sidebar: some View {
    List(selection: selectionBinding) {
      Section {
        ForEach(SettingsTab.allCases) { tab in
          HStack(spacing: 8) {
            Label(tab.title, systemImage: tab.symbol)
              .font(.system(size: 13, weight: selectedTab == tab ? .medium : .regular))
            Spacer()
            if tabNeedsAttention(tab) {
              Circle()
                .fill(.orange)
                .frame(width: 6, height: 6)
                .accessibilityLabel("需要配置")
            }
          }
          .tag(tab)
        }
      } header: {
        HStack(spacing: 8) {
          FluidVoiceMark(
            bands: [0.22, 0.48, 0.78, 0.96, 0.78, 0.48, 0.22],
            level: 0.45,
            active: false,
            smart: state.mode.isSmart,
            barCount: 5,
            barWidth: 2.0,
            barSpacing: 2.0,
            height: 14
          )
          Text("Murmur")
            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
        }
        .textCase(nil)
        .padding(.bottom, 6)
      }
    }
    .listStyle(.sidebar)
    .safeAreaInset(edge: .bottom) {
      Button {
        state.toggleCapsulePreview()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: state.previewActive ? "eye.fill" : "macwindow.on.rectangle")
            .font(.system(size: 12, weight: .medium))
          Text(state.previewActive ? "关闭胶囊预览" : "预览悬浮胶囊")
            .font(.system(size: 12, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
      }
      .buttonStyle(.glass)
      .controlSize(.regular)
      .tint(state.previewActive ? .accentColor : nil)
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
      .accessibilityLabel(state.previewActive ? "关闭悬浮胶囊预览" : "在桌面预览悬浮胶囊")
    }
  }

  private func tabNeedsAttention(_ tab: SettingsTab) -> Bool {
    switch tab {
    case .trigger: return !state.globeSetting.isClean
    case .audio: return !state.micAuthorized || !state.accessibilityTrusted
    case .engine: return !state.hasAPIKey
    }
  }

  // MARK: - Unified Detail Canvas (Clean Floating Hero + Native Grouped Form)
  private var detailStage: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 14) {
        Text(selectedTab.title)
          .font(.system(size: 20, weight: .semibold))
          .tracking(-0.4)
          .foregroundStyle(.primary)

        switch selectedTab {
        case .trigger:
          triggerHeroStage
        case .audio:
          audioHeroStage
        case .engine:
          engineHeroStage
        }
      }
      .padding(.horizontal, 22)
      .padding(.top, 20)
      .padding(.bottom, 6)

      Form {
        switch selectedTab {
        case .trigger:
          triggerFormSections
        case .audio:
          audioFormSections
        case .engine:
          engineFormSections
        }
      }
      .formStyle(.grouped)
      .scrollEdgeEffectStyle(.soft, for: .vertical)
    }
  }

  // MARK: - Tab 1: Sculpted Magic Keyboard `fn` Keycap + Native Form
  private var triggerHeroStage: some View {
    VStack(spacing: 10) {
      ZStack {
        // Subtle ambient contact shadow under keycap
        RoundedRectangle(cornerRadius: MurmurRadius.keycap, style: .continuous)
          .fill(Color.black.opacity(colorScheme == .dark ? 0.50 : 0.14))
          .frame(width: 72, height: 72)
          .blur(radius: state.fnPhysicallyDown ? 3 : 10)
          .offset(y: state.fnPhysicallyDown ? 2 : 7)

        // Sculpted physical Apple Magic Keyboard keycap
        VStack {
          HStack {
            Spacer()
            Text("fn")
              .font(.system(size: 13.5, weight: .medium, design: .rounded))
              .foregroundStyle(state.fnPhysicallyDown ? Color.accentColor : Color.primary)
          }
          Spacer()
          HStack {
            Image(systemName: "globe")
              .font(.system(size: 16.5, weight: .regular))
              .foregroundStyle(state.fnPhysicallyDown ? Color.accentColor : Color.secondary)
            Spacer()
          }
        }
        .padding(12)
        .frame(width: 76, height: 76)
        .background {
          let shape = RoundedRectangle(cornerRadius: MurmurRadius.keycap, style: .continuous)
          ZStack {
            shape.fill(MurmurColor.keycapGradient(for: colorScheme))
            if state.fnPhysicallyDown {
              shape.fill(Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.08))
            }
            // Sculpted top bevel catch-light + hairline perimeter
            shape.strokeBorder(
              LinearGradient(
                colors: [
                  Color.white.opacity(colorScheme == .dark ? 0.24 : 0.95),
                  Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.10),
                ],
                startPoint: .top,
                endPoint: .bottom
              ),
              lineWidth: 0.8
            )
          }
        }
        .scaleEffect(state.fnPhysicallyDown ? 0.96 : 1.0)
        .offset(y: state.fnPhysicallyDown ? 2.5 : 0)
      }
        .frame(height: 82)
      .animation(.spring(duration: 0.18, bounce: 0.15), value: state.fnPhysicallyDown)

      Text(fnTestCaption)
        .font(.system(size: 12))
        .foregroundStyle(state.fnPhysicallyDown ? Color.accentColor : Color.secondary)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 2)
  }

  private var fnTestCaption: String {
    if state.fnPhysicallyDown { return "已检测到 Fn 按下" }
    switch state.fnTestGesture {
    case "ptt": return "刚刚触发：长按说话（松手写入光标）"
    case "handsfree": return "刚刚触发：轻点免提开关"
    default: return "按下键盘 Fn 实时测试 · 长按说话 / 轻点免提"
    }
  }

  @ViewBuilder
  private var triggerFormSections: some View {
    Section("手势") {
      gestureRow(
        symbol: "hand.tap",
        title: "长按说话",
        detail: "按住 Fn 说话，松手写入光标",
        active: state.fnTestGesture == "ptt"
      )
      gestureRow(
        symbol: "dot.radiowaves.left.and.right",
        title: "轻点免提",
        detail: "轻点开启，再点一次结束",
        active: state.fnTestGesture == "handsfree"
      )
      gestureRow(
        symbol: "escape",
        title: "随时取消",
        detail: "听写中按 Esc 清空且不留痕",
        active: false
      )
    }

    Section("系统与悬浮胶囊") {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text("系统地球键冲突")
            .font(.system(size: 13, weight: .regular))
          Text(
            state.globeSetting.isClean
              ? "已设为“不执行任何操作”，可放心使用 Fn"
              : "请在键盘设置中将地球键设为“不执行任何操作”"
          )
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
        }
        Spacer()
        if state.globeSetting.isClean {
          Label("已就绪", systemImage: "checkmark")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        } else {
          Button("去设置") {
            if let url = URL(
              string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
            {
              NSWorkspace.shared.open(url)
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }

      Toggle(
        "登录 macOS 时自动启动",
        isOn: Binding(
          get: { launchAtLogin },
          set: { newValue in
            launchAtLogin = newValue
            LaunchAtLogin.setEnabled(newValue)
            launchAtLogin = LaunchAtLogin.isEnabled
          }
        )
      )

      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text("悬浮胶囊位置")
            .font(.system(size: 13, weight: .regular))
          Text("可拖拽调整；长按悬停可锁免提，长稿悬停或滚轮展开")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button(resetConfirmed ? "已居中" : "重置居中") {
          state.resetCapsulePosition()
          resetConfirmed = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { resetConfirmed = false }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
  }

  private func gestureRow(symbol: String, title: String, detail: String, active: Bool) -> some View
  {
    HStack(spacing: 10) {
      Image(systemName: symbol)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(active ? Color.accentColor : Color.secondary)
        .frame(width: 18)
      Text(title)
        .font(.system(size: 13, weight: active ? .semibold : .regular))
        .foregroundStyle(active ? Color.accentColor : Color.primary)
      Spacer()
      Text(detail)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }
  }

  // MARK: - Tab 2: 24-Bar Optical Acoustic Chamber + Native Audio & Permission Form
  private var audioHeroStage: some View {
    ZStack {
      RoundedRectangle(cornerRadius: MurmurRadius.stage, style: .continuous)
        .fill(MurmurColor.acousticChamber(for: colorScheme))

      if state.micAuthorized {
        FluidVoiceMark(
          bands: state.monitorBands,
          level: state.monitorBands.max() ?? 0.14,
          active: true,
          smart: state.mode.isSmart,
          barCount: 24,
          barWidth: 3.0,
          barSpacing: 6.0,
          height: 46
        )
      } else {
        HStack(spacing: 8) {
          Image(systemName: "mic.slash")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
          Text("开启下方麦克风权限后，可实时观察拾音示波")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
        }
      }
    }
    .frame(maxWidth: .infinity)
    .frame(height: 88)
  }

  @ViewBuilder
  private var audioFormSections: some View {
    Section("音频") {
      Picker("输入麦克风", selection: $state.selectedMicUID) {
        Text("跟随系统默认").tag("")
        if !state.inputDevices.isEmpty {
          Divider()
          ForEach(state.inputDevices) { device in
            Text(device.name).tag(device.id)
          }
        }
      }

      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text("开麦与交付提示音")
            .font(.system(size: 13))
          Text("开始听写、锁定免提与落稿时播放轻柔微音效")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
        Spacer()
        if state.soundEnabled {
          Button("试听") {
            SoundEffects.shared.play(.start, enabled: true)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
        Toggle("", isOn: $state.soundEnabled)
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
          .accessibilityLabel("开麦与交付提示音")
      }
    }

    Section("系统权限") {
      permissionRow(
        symbol: "mic.fill",
        title: "麦克风权限",
        subtitle: "按下 Fn 时实时采音",
        granted: state.micAuthorized
      ) {
        requestMicrophonePermission()
      }

      permissionRow(
        symbol: "hand.raised.fill",
        title: "辅助功能权限",
        subtitle: "全局监听 Fn 与自动写入光标",
        granted: state.accessibilityTrusted
      ) {
        openPrivacy("Accessibility")
      }
    }
  }

  private func permissionRow(
    symbol: String, title: String, subtitle: String, granted: Bool, action: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 10) {
      Image(systemName: symbol)
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(granted ? Color.secondary : Color.orange)
        .frame(width: 18)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.system(size: 13))
        Text(subtitle)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }
      Spacer()
      if granted {
        Label("已允许", systemImage: "checkmark")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      } else {
        Button("前往授权", action: action)
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
      }
    }
  }

  private func requestMicrophonePermission() {
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    if status == .notDetermined {
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        Task { @MainActor in
          state.refreshSystemState()
          if granted { state.startMicMonitor() }
        }
      }
    } else {
      openPrivacy("Microphone")
    }
  }

  // MARK: - Tab 3: Mode Comparison Selector + Native Keychain Form
  private var engineHeroStage: some View {
    HStack(spacing: 12) {
      modeOptionCard(
        .verbatim,
        symbol: "waveform",
        title: "原声直出",
        subtitle: "保留口癖、停顿与原意",
        example: "“先按百分之十五，呃，百分之五十”",
        accent: Color.primary
      )
      modeOptionCard(
        .smart,
        symbol: "sparkles",
        title: "智能整理",
        subtitle: "自动梳理语序与标点",
        example: "“先按百分之五十执行。”",
        accent: MurmurColor.smartAccent(for: colorScheme)
      )
    }
  }

  private func modeOptionCard(
    _ target: TranscriptionMode,
    symbol: String,
    title: String,
    subtitle: String,
    example: String,
    accent: Color
  ) -> some View {
    let active = state.mode == target
    let shape = RoundedRectangle(cornerRadius: MurmurRadius.modeCard, style: .continuous)
    return Button {
      withAnimation(.spring(duration: 0.24, bounce: 0.12)) {
        state.mode = target
      }
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(active ? accent : Color.secondary)
          Text(title)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.primary)
          Spacer()
          Image(systemName: active ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(active ? Color.accentColor : Color.secondary.opacity(0.45))
        }

        Text(subtitle)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        Text(example)
          .font(.system(size: 11.5))
          .foregroundStyle(active ? Color.primary.opacity(0.84) : Color.secondary.opacity(0.80))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            MurmurColor.recessedSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
          )
      }
      .padding(13)
      .frame(maxWidth: .infinity, alignment: .topLeading)
      .frame(height: 118, alignment: .topLeading)
      .background {
        shape.fill(
          active
            ? (colorScheme == .dark ? Color.white.opacity(0.09) : Color.white.opacity(0.82))
            : MurmurColor.recessedSurface(for: colorScheme)
        )
        if active {
          shape.strokeBorder(
            Color.accentColor.opacity(colorScheme == .dark ? 0.55 : 0.45),
            lineWidth: 1.0
          )
        }
      }
    }
    .buttonStyle(.plain)
    .keyboardFocusShape(shape)
    .accessibilityLabel("\(title)，\(subtitle)")
    .accessibilityAddTraits(active ? .isSelected : [])
  }

  @ViewBuilder
  private var engineFormSections: some View {
    Section {
      if !state.hasAPIKey || replacingKey {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSave = !trimmed.isEmpty

        HStack(spacing: 10) {
          SecureField("", text: $apiKeyInput, prompt: Text("粘贴 Gemini API Key（AIza...）"))
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Gemini API 密钥输入框")
            .onSubmit {
              if canSave && !verifying { saveAndVerifyKey() }
            }

          if verifying {
            ProgressView()
              .controlSize(.small)
          } else {
            if replacingKey {
              Button("取消") {
                replacingKey = false
                apiKeyInput = ""
                verifyError = nil
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }

            Button(verifyError == nil ? "保存并校验" : "重试校验") {
              saveAndVerifyKey()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canSave)
          }
        }
      } else {
        HStack(spacing: 10) {
          Text("API 密钥")
            .font(.system(size: 13))
          Spacer()
          if verifying {
            HStack(spacing: 6) {
              ProgressView().controlSize(.small)
              Text("正在校验…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
          } else if verifyError != nil {
            Label("连接异常", systemImage: "exclamationmark.triangle.fill")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.orange)
          } else if let ms = verifyLatencyMS {
            Text("已连接 · \(ms) ms")
              .font(.system(size: 12))
              .monospacedDigit()
              .foregroundStyle(.secondary)
          } else {
            Label("已存入钥匙串", systemImage: "checkmark")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
          }

          Button("测试连接") {
            verifyStoredKey()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(verifying)

          Button("更换") {
            replacingKey = true
            verifyError = nil
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(verifying)
        }
      }

      if let verifyError {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .padding(.top, 1.5)
          Text("校验失败：\(verifyError)")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 4)
          if (!state.hasAPIKey || replacingKey)
            && !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !verifying
          {
            Button("仍保存（离线）") {
              saveKeyOffline()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
      }
    } header: {
      HStack {
        Text("Gemini API 密钥")
        Spacer()
        if !state.hasAPIKey || replacingKey {
          Button {
            if let url = URL(string: "https://aistudio.google.com/apikey") {
              NSWorkspace.shared.open(url)
            }
          } label: {
            HStack(spacing: 3) {
              Text("前往 Google AI Studio 获取密钥")
              Image(systemName: "arrow.up.forward")
                .font(.system(size: 9.5, weight: .semibold))
            }
            .font(.system(size: 11.5))
            .foregroundStyle(Color.accentColor)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Capsule())
        }
      }
    } footer: {
      Text("引擎：Gemini Live · \(GeminiClient.model) · 密钥仅存于本机钥匙串")
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.tertiary)
    }
  }

  private func saveAndVerifyKey() {
    let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    verifying = true
    verifyError = nil
    verifyLatencyMS = nil

    Task { @MainActor in
      let result = await GeminiClient.verifyAPIKey(trimmed)
      verifying = false
      switch result {
      case .success(let ms):
        do {
          try KeychainStore.saveKey(trimmed)
          state.hasAPIKey = true
          verifyLatencyMS = ms
          replacingKey = false
          apiKeyInput = ""
          SoundEffects.shared.play(.copied, enabled: state.soundEnabled)
        } catch {
          verifyError = error.localizedDescription
        }
      case .failure(let err):
        verifyError = err.localizedDescription
      }
    }
  }

  private func saveKeyOffline() {
    let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    do {
      try KeychainStore.saveKey(trimmed)
      state.hasAPIKey = true
      verifyLatencyMS = nil
      verifyError = nil
      replacingKey = false
      apiKeyInput = ""
      SoundEffects.shared.play(.copied, enabled: state.soundEnabled)
    } catch {
      verifyError = error.localizedDescription
    }
  }

  private func verifyStoredKey() {
    verifying = true
    verifyError = nil
    verifyLatencyMS = nil
    Task { @MainActor in
      let stored = await Task.detached(priority: .userInitiated) { KeychainStore.readKey() }.value
      let result = await GeminiClient.verifyAPIKey(stored)
      verifying = false
      switch result {
      case .success(let ms):
        verifyLatencyMS = ms
        SoundEffects.shared.play(.copied, enabled: state.soundEnabled)
      case .failure(let err):
        verifyError = err.localizedDescription
      }
    }
  }

  private func openPrivacy(_ pane: String) {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)
    {
      NSWorkspace.shared.open(url)
    }
  }
}
