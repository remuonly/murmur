import SwiftUI

struct MenuBarPopover: View {
  @ObservedObject var state: Coordinator
  let openSettings: (SettingsTab) -> Void

  @Namespace private var modeNS
  @State private var expandedPrimary = false
  @State private var showHistory = false
  @State private var showReview = false
  @State private var editingID: UUID?
  @State private var editedText = ""
  @State private var copiedID: UUID?
  @State private var restoredPulse = false
  @Environment(\.colorScheme) private var colorScheme

  private var delivered: [Draft] { state.drafts.filter { !$0.isReview } }
  private var reviews: [Draft] { state.drafts.filter(\.isReview) }
  private var hasReviewArea: Bool { !reviews.isEmpty || state.holdingOverflow != nil }

  var body: some View {
    GlassEffectContainer(spacing: 10) {
      VStack(spacing: MurmurSpace.md) {
        topBar

        if state.needsSetup {
          setupAttentionStrip
        }

        heroSection

        if delivered.count > 1 || hasReviewArea {
          VStack(spacing: 0) {
            if delivered.count > 1 {
              earlierSection
            }
            if delivered.count > 1 && hasReviewArea {
              Divider().opacity(0.18).padding(.vertical, 4)
            }
            if hasReviewArea {
              reviewSection
            }
          }
        }

        bottomTriggerBar
      }
      .padding(14)
      .frame(width: 336)
      .animation(.spring(duration: 0.26, bounce: 0.14), value: state.mode)
      .animation(.spring(duration: 0.26, bounce: 0.12), value: expandedPrimary)
      .animation(.spring(duration: 0.26, bounce: 0.12), value: showHistory)
      .animation(.spring(duration: 0.26, bounce: 0.12), value: showReview)
      .animation(.spring(duration: 0.26, bounce: 0.14), value: state.phase)
      .onAppear { state.refreshSystemState() }
    }
  }

  // MARK: - Top Liquid Glass Control Bar
  private var topBar: some View {
    HStack(spacing: MurmurSpace.sm) {
      HStack(spacing: 2) {
        modeChip(.verbatim, symbol: "waveform", title: "原声")
        modeChip(.smart, symbol: "sparkles", title: "智能")
      }
      .padding(3)
      .glassEffect(.regular, in: Capsule())
      .disabled(state.phase != .idle)
      .opacity(state.phase == .idle ? 1 : 0.55)

      Spacer()

      Button {
        openSettings(state.needsSetup ? preferredSetupTab : .trigger)
      } label: {
        ZStack(alignment: .topTrailing) {
          Image(systemName: "slider.horizontal.3")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: 28, height: 28)
            .contentShape(Circle())
          if state.needsSetup {
            Circle()
              .fill(.orange)
              .frame(width: 5.5, height: 5.5)
              .offset(x: -4, y: 4)
          }
        }
      }
      .buttonStyle(.plain)
      .keyboardFocusShape(Circle())
      .glassEffect(.regular.interactive(), in: Circle())
      .help("设置 (⌘,)")
      .accessibilityLabel("设置")

      Menu {
        Button {
          state.toggleCapsulePreview()
        } label: {
          Label(
            state.previewActive ? "结束胶囊预览" : "预览悬浮胶囊",
            systemImage: "macwindow.on.rectangle"
          )
        }
        Button {
          state.clearDeliveredDrafts()
        } label: {
          Label("清除历史记录", systemImage: "trash")
        }
        .disabled(delivered.isEmpty)
        Divider()
        Button {
          NSApp.terminate(nil)
        } label: {
          Label("退出 Murmur", systemImage: "power")
        }
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.primary)
          .frame(width: 28, height: 28)
          .contentShape(Circle())
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .frame(width: 28, height: 28)
      .keyboardFocusShape(Circle())
      .glassEffect(.regular.interactive(), in: Circle())
      .help("更多")
      .accessibilityLabel("更多选项")
    }
  }

  private func modeChip(_ target: TranscriptionMode, symbol: String, title: String) -> some View {
    let selected = state.mode == target
    let smartColor = MurmurColor.smartAccent(for: colorScheme)
    return Button {
      state.mode = target
    } label: {
      HStack(spacing: 4.5) {
        Image(systemName: symbol)
          .font(.system(size: 11, weight: selected ? .semibold : .regular))
          .foregroundStyle(
            selected ? (target.isSmart ? smartColor : Color.primary) : Color.secondary)
        Text(title)
          .font(.system(size: 12, weight: selected ? .semibold : .regular))
          .foregroundStyle(selected ? Color.primary : Color.secondary)
      }
      .padding(.horizontal, 10)
      .frame(height: 24)
      .background {
        if selected {
          Capsule()
            .fill(
              colorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.85)
            )
            .matchedGeometryEffect(id: "modeIndicator", in: modeNS)
        }
      }
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .keyboardFocusShape(Capsule())
    .help(target.isSmart ? "智能整理：梳理语序与标点" : "原声直出：逐字保留原意")
    .accessibilityLabel(target.isSmart ? "智能整理" : "原声直出")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var preferredSetupTab: SettingsTab {
    if !state.hasAPIKey { return .engine }
    if !state.micAuthorized || !state.accessibilityTrusted { return .audio }
    return .trigger
  }

  // MARK: - Single Restrained Setup Strip
  private var missingSummaryText: String {
    var labels: [String] = []
    if !state.hasAPIKey { labels.append("API 密钥") }
    if !state.micAuthorized { labels.append("麦克风") }
    if !state.accessibilityTrusted { labels.append("辅助功能") }
    return "需配置" + labels.joined(separator: "、")
  }

  private var setupAttentionStrip: some View {
    Button {
      openSettings(preferredSetupTab)
    } label: {
      HStack(spacing: 7) {
        Image(systemName: "exclamationmark.circle.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.orange)
        Text(missingSummaryText)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        Image(systemName: "chevron.right")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 11)
      .frame(height: 32)
      .background(
        Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.09),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      )
    }
    .buttonStyle(.plain)
    .keyboardFocusShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .help("打开设置完成配置")
    .accessibilityLabel(missingSummaryText)
    .accessibilityHint("点击打开设置")
  }

  // MARK: - Hero Surface (Recessed Draft or Bare Floating Acoustic Stage)
  @ViewBuilder
  private var heroSection: some View {
    if let primary = delivered.first {
      draftSurface(primary, primary: true)
    } else {
      emptyAcousticStage
    }
  }

  /// Bare floating directly on macOS 26 Liquid Glass popover — zero opaque card container.
  private var emptyAcousticStage: some View {
    let listening = state.phase == .listening
    return VStack(spacing: 14) {
      FluidVoiceMark(
        bands: listening ? state.bands : [0.16, 0.28, 0.42, 0.56, 0.42, 0.28, 0.16],
        level: listening ? state.level : 0.20,
        active: listening,
        handsFree: listening && state.handsFree,
        smart: state.mode.isSmart,
        barCount: 15,
        barWidth: 2.5,
        barSpacing: 3.5,
        height: 26
      )

      HStack(spacing: 7) {
        HStack(spacing: 4) {
          Image(systemName: "globe")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
          Text("fn")
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
          MurmurColor.recessedSurface(for: colorScheme),
          in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        )

        Text(listening ? "正在聆听，轻点下方结束" : "长按说话 · 轻点免提")
          .font(.system(size: 11.5, weight: .regular))
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 22)
  }

  // MARK: - Borderless Shadowless Recessed Draft Surface
  private func draftSurface(_ draft: Draft, primary: Bool, onEdit: (() -> Void)? = nil)
    -> some View
  {
    let isCopied = copiedID == draft.id
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text(destinationLabel(for: draft))
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)

        if draft.mode.isSmart {
          HStack(spacing: 2.5) {
            Image(systemName: "sparkles")
              .font(.system(size: 9.5, weight: .semibold))
            Text("智能")
              .font(.system(size: 10.5, weight: .medium))
          }
          .foregroundStyle(MurmurColor.smartAccent(for: colorScheme))
        }

        Spacer()

        Text(draft.date, style: .time)
          .font(.system(size: 11, weight: .regular))
          .monospacedDigit()
          .foregroundStyle(.tertiary)

        if primary && state.clipboard.restorable {
          Button {
            state.clipboard.restore()
            state.objectWillChange.send()
            VoiceOverAnnouncer.announce("已恢复覆盖前的剪贴板")
            restoredPulse = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { restoredPulse = false }
          } label: {
            Image(systemName: restoredPulse ? "checkmark" : "arrow.uturn.backward")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(restoredPulse ? Color.accentColor : Color.secondary)
              .contentTransition(.symbolEffect(.replace))
              .frame(width: 22, height: 22)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Circle())
          .help("恢复覆盖前的剪贴板")
          .accessibilityLabel("恢复覆盖前的剪贴板")
        }

        if let onEdit {
          Button(action: onEdit) {
            Image(systemName: "pencil")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 22, height: 22)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Circle())
          .help("修改")
          .accessibilityLabel("修改待核对稿")
        }

        Button {
          copyDraft(draft)
        } label: {
          Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isCopied ? Color.accentColor : Color.secondary)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .keyboardFocusShape(Circle())
        .help("拷贝")
        .accessibilityLabel(isCopied ? "已拷贝" : "拷贝草稿")
      }

      Button {
        copyDraft(draft)
      } label: {
        Group {
          if primary && expandedPrimary {
            ScrollView {
              Text(draft.text)
                .font(.system(size: 13.5))
                .lineSpacing(3.5)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .frame(height: expandedHeight(for: draft.text))
          } else {
            Text(draft.text)
              .font(.system(size: primary ? 13.5 : 12.5))
              .lineSpacing(3.5)
              .foregroundStyle(.primary)
              .lineLimit(primary ? 3 : 2)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .keyboardFocusShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .help("单击拷贝")
      .accessibilityLabel(draft.text)
      .accessibilityHint("单击拷贝到剪贴板")

      if primary && exceedsThreeLines(draft.text) {
        HStack {
          Spacer()
          Button {
            expandedPrimary.toggle()
          } label: {
            Image(systemName: expandedPrimary ? "chevron.up" : "chevron.down")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(width: 32, height: 14)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Capsule())
          .help(expandedPrimary ? "收起" : "展开全文")
          .accessibilityLabel(expandedPrimary ? "收起全文" : "展开全文")
          Spacer()
        }
        .padding(.top, -2)
      }
    }
    .padding(primary ? 13 : 10)
    .background {
      let radius: CGFloat = primary ? MurmurRadius.popoverCard : 11
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .fill(
          isCopied
            ? Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10)
            : MurmurColor.recessedSurface(for: colorScheme)
        )
    }
  }

  private func destinationLabel(for draft: Draft) -> String {
    switch draft.destination {
    case .cursor: "已写入光标"
    case .clipboard: "已拷贝到剪贴板"
    case .saved: "已保存"
    case .review: "待核对"
    }
  }

  private func primaryTextMetrics(for text: String) -> (lines: Int, height: CGFloat) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 3.5
    paragraph.lineBreakMode = .byWordWrapping
    let storage = NSTextStorage(
      string: text,
      attributes: [
        .font: NSFont.systemFont(ofSize: 13.5),
        .paragraphStyle: paragraph,
      ]
    )
    let container = NSTextContainer(
      size: NSSize(width: CGFloat(282), height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    let layout = NSLayoutManager()
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    layout.ensureLayout(for: container)

    var lineCount = 0
    let glyphRange = layout.glyphRange(for: container)
    layout.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, _, _ in
      lineCount += 1
    }
    let used = layout.usedRect(for: container)
    return (lineCount, ceil(used.height))
  }

  private func exceedsThreeLines(_ text: String) -> Bool {
    primaryTextMetrics(for: text).lines > 3
  }

  private func expandedHeight(for text: String) -> CGFloat {
    let height = primaryTextMetrics(for: text).height
    return min(176, max(44, height + 8))
  }

  // MARK: - Clean Borderless History Row
  private var earlierSection: some View {
    VStack(spacing: 6) {
      Button {
        showHistory.toggle()
      } label: {
        HStack(spacing: 6) {
          Text("最近记录")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
          Spacer()
          Text("\(delivered.count - 1)")
            .font(.system(size: 11.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
          Image(systemName: "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(showHistory ? 90 : 0))
        }
        .padding(.horizontal, 4)
        .frame(height: 28)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .keyboardFocusShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .help("展开或收起最近记录")
      .accessibilityLabel("最近记录，共 \(delivered.count - 1) 条")
      .accessibilityValue(showHistory ? "已展开" : "已收起")

      if showHistory {
        VStack(spacing: 6) {
          ForEach(delivered.dropFirst()) { draft in
            draftSurface(draft, primary: false)
          }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
      }
    }
  }

  // MARK: - Unified Review & Overflow Section (Single Focused Attention Area)
  private var reviewSection: some View {
    let isFull = state.holdingOverflow != nil
    return VStack(spacing: 8) {
      Button {
        showReview.toggle()
      } label: {
        HStack(spacing: 7) {
          Circle()
            .fill(.orange)
            .frame(width: 6, height: 6)
          Text(isFull ? "待核对（已满）" : "待核对")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
          Spacer()
          Text("\(reviews.count)")
            .font(.system(size: 11.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
          Image(systemName: "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(showReview ? 90 : 0))
        }
        .padding(.horizontal, 4)
        .frame(height: 28)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .keyboardFocusShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .help("查看待核对草稿")
      .accessibilityLabel(isFull ? "待核对已满，共 \(reviews.count) 条" : "待核对草稿，共 \(reviews.count) 条")
      .accessibilityValue(showReview ? "已展开" : "已收起")

      if isFull {
        overflowDecisionRow
      }

      if showReview {
        VStack(spacing: 6) {
          ForEach(reviews) { draft in
            if editingID == draft.id {
              VStack(spacing: 8) {
                TextEditor(text: $editedText)
                  .font(.system(size: 13))
                  .scrollContentBackground(.hidden)
                  .frame(height: 76)
                  .padding(8)
                  .background(
                    MurmurColor.recessedSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                  )
                  .accessibilityLabel("编辑待核对草稿")
                HStack(spacing: 8) {
                  Spacer()
                  Button("取消") {
                    editingID = nil
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                  .keyboardShortcut(.cancelAction)
                  .help("取消 (Esc)")

                  Button("保存") {
                    state.editDraft(draft.id, text: editedText)
                    editingID = nil
                  }
                  .buttonStyle(.borderedProminent)
                  .controlSize(.small)
                  .keyboardShortcut(.return, modifiers: .command)
                  .disabled(editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                  .help("保存 (⌘↩)")
                }
              }
            } else {
              draftSurface(draft, primary: false) {
                editedText = draft.text
                editingID = draft.id
              }
            }
          }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
      }
    }
  }

  private var overflowDecisionRow: some View {
    HStack(spacing: 8) {
      Text("需腾出 1 槽继续")
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)

      Spacer(minLength: 4)

      Button("拷旧并换") {
        state.resolveOverflow(copyOld: true)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
      .help("先将最早一条待核对稿拷入剪贴板，再替换为新稿")
      .accessibilityLabel("拷贝最早的待核对稿并替换")

      Button("替换") {
        state.resolveOverflow(copyOld: false)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .help("直接丢弃最早一条待核对稿并替换为新稿")
      .accessibilityLabel("直接替换最早的待核对稿")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(
      MurmurColor.recessedSurface(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 10, style: .continuous)
    )
  }

  // MARK: - Full-Width Native Liquid Glass Trigger Bar (Zero Duplicate Waveform)
  private var bottomTriggerBar: some View {
    let listening = state.phase == .listening
    let busy = !(state.phase == .idle || state.phase == .listening)
    return Button {
      if listening {
        state.finish()
      } else {
        state.begin()
        state.handsFree = true
      }
    } label: {
      HStack(spacing: 7) {
        if listening {
          Image(systemName: "stop.fill")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.red)
          Text("结束听写")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
        } else {
          Image(systemName: "mic.fill")
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(
              state.mode.isSmart ? MurmurColor.smartAccent(for: colorScheme) : Color.primary)
          Text("开始免提听写")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.primary)
        }
      }
      .frame(maxWidth: .infinity)
      .frame(height: 38)
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .keyboardFocusShape(Capsule())
    .glassEffect(
      listening
        ? .regular.tint(Color.red.opacity(0.20)).interactive()
        : .regular.interactive(),
      in: Capsule()
    )
    .disabled(busy)
    .opacity(busy ? 0.5 : 1)
    .help(listening ? "结束听写" : "开始免提听写")
    .accessibilityLabel(listening ? "结束听写" : "开始免提听写")
  }

  private func copyDraft(_ draft: Draft) {
    guard state.clipboard.write(draft.text) != nil else { return }
    SoundEffects.shared.play(.copied, enabled: state.soundEnabled)
    VoiceOverAnnouncer.announce("已拷贝到剪贴板")
    copiedID = draft.id
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
      if copiedID == draft.id { copiedID = nil }
    }
  }
}
