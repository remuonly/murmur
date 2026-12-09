import AppKit
import SwiftUI

@MainActor
private final class CapsulePointer: ObservableObject {
  @Published var inside = false
  @Published var scrollRequestedExpand = false
}

@MainActor
private final class CapsuleHostingView: NSHostingView<CapsuleHUDView> {
  private var trackingArea: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    updatePointer()
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    updatePointer()
  }

  override func scrollWheel(with event: NSEvent) {
    if abs(event.scrollingDeltaY) > 1.5 {
      rootView.pointer.scrollRequestedExpand = true
    }
    super.scrollWheel(with: event)
  }

  func updatePointer() {
    guard let panel = window, panel.isVisible else { return }
    let insetFrame = panel.frame.insetBy(
      dx: CapsulePanel.shadowMargin - 4, dy: CapsulePanel.shadowMargin - 4)
    let inside = NSMouseInRect(NSEvent.mouseLocation, insetFrame, false)
    if rootView.pointer.inside != inside {
      rootView.pointer.inside = inside
      if !inside { rootView.pointer.scrollRequestedExpand = false }
    }
  }
}

final class CapsulePanel: NSPanel {
  static let shadowMargin: CGFloat = 24
  static let defaultBottomInset: CGFloat = 36

  var editingDraft = false
  var onOpenSettings: (() -> Void)?
  private var presentation = 0

  override var canBecomeKey: Bool { editingDraft }
  override var canBecomeMain: Bool { false }

  init(_ state: Coordinator) {
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 120, height: 84),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = .floating
    hidesOnDeactivate = false
    isMovableByWindowBackground = true
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    let pointer = CapsulePointer()
    let host = CapsuleHostingView(rootView: CapsuleHUDView(state: state, pointer: pointer))
    host.sizingOptions = []
    contentView = host
  }

  private func targetScreen() -> NSScreen? {
    NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
      ?? NSScreen.main
  }

  func present() {
    guard let screen = targetScreen() else { return }
    let area = screen.visibleFrame
    if !isVisible {
      let dx = UserDefaults.standard.double(forKey: "hudX")
      let dy = UserDefaults.standard.double(forKey: "hudY")
      let origin = clampedOrigin(
        x: area.midX - frame.width / 2 + dx,
        y: area.minY + Self.defaultBottomInset - Self.shadowMargin + dy,
        size: frame.size,
        in: area
      )
      setFrameOrigin(origin)
    }
    presentation += 1
    alphaValue = 1
    orderFrontRegardless()
    (contentView as? CapsuleHostingView)?.updatePointer()
  }

  func recenter() {
    guard let screen = targetScreen() else { return }
    let area = screen.visibleFrame
    let origin = clampedOrigin(
      x: area.midX - frame.width / 2,
      y: area.minY + Self.defaultBottomInset - Self.shadowMargin,
      size: frame.size,
      in: area
    )
    if isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.24
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animator().setFrameOrigin(origin)
      }
    } else {
      setFrameOrigin(origin)
    }
  }

  func fit(_ size: CGSize) {
    let rounded = CGSize(width: ceil(size.width), height: ceil(size.height))
    guard rounded.width > 0, rounded.height > 0,
      abs(rounded.width - frame.width) > 0.5 || abs(rounded.height - frame.height) > 0.5
    else { return }

    // Keep horizontal center and bottom edge anchored smoothly while growing upward.
    var origin = CGPoint(x: frame.midX - rounded.width / 2, y: frame.minY)
    if let area = (screen ?? targetScreen())?.visibleFrame {
      origin = clampedOrigin(x: origin.x, y: origin.y, size: rounded, in: area)
    }
    let target = NSRect(origin: origin, size: rounded)
    let isExpandCollapse = abs(rounded.height - frame.height) > 56
    if isVisible && isExpandCollapse && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.20
        context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        animator().setFrame(target, display: true)
      }
    } else {
      setFrame(target, display: true)
    }
  }

  func dismiss(after delay: TimeInterval, duration: TimeInterval) {
    let token = presentation
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.presentation == token else { return }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : duration
        self.animator().alphaValue = 0
      }
    }
  }

  private func clampedOrigin(x: CGFloat, y: CGFloat, size: CGSize, in area: NSRect) -> NSPoint {
    let pad = Self.shadowMargin
    let minX = area.minX - pad + 8
    let maxX = area.maxX - size.width + pad - 8
    let minY = area.minY - pad + 8
    let maxY = area.maxY - size.height + pad - 8
    return NSPoint(
      x: max(minX, min(x, max(minX, maxX))),
      y: max(minY, min(y, max(minY, maxY)))
    )
  }

  override func sendEvent(_ event: NSEvent) {
    super.sendEvent(event)
    if event.type == .leftMouseUp, let area = (screen ?? targetScreen())?.visibleFrame {
      UserDefaults.standard.set(frame.midX - area.midX, forKey: "hudX")
      UserDefaults.standard.set(
        frame.minY - (area.minY + Self.defaultBottomInset - Self.shadowMargin), forKey: "hudY")
    }
  }
}

struct CapsuleHUDView: View {
  @ObservedObject var state: Coordinator
  @ObservedObject fileprivate var pointer: CapsulePointer

  @Namespace private var glassNS
  @State private var pinned = false
  @State private var editing = false
  @State private var replacement = ""
  @State private var copiedFeedback = false
  @FocusState private var editorFocused: Bool
  @Environment(\.colorScheme) private var colorScheme

  private let maxTextWidth: CGFloat = 336
  private let fontSize: CGFloat = 14
  private let lineSpacing: CGFloat = 4
  private let compactMaxHeight: CGFloat = 68
  private let expandedMaxHeight: CGFloat = 200

  private var nsFont: NSFont { NSFont.systemFont(ofSize: fontSize, weight: .regular) }
  private var utterance: String { state.final + state.interim }
  private var isReviewing: Bool { state.phase == .review }
  private var isNotice: Bool {
    if case .notice = state.phase { return true }
    return false
  }
  private var showsHandsFreeDot: Bool {
    state.phase == .listening && state.handsFree
  }
  private var showsEmptyReviewError: Bool {
    isReviewing && utterance.isEmpty && !state.message.isEmpty
  }
  private var isWaterdrop: Bool {
    utterance.isEmpty && !isReviewing && !isNotice && !editing
  }

  private var textWidth: CGFloat {
    guard !utterance.isEmpty else { return 0 }
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = lineSpacing
    let measured = (utterance as NSString).size(withAttributes: [
      .font: nsFont, .paragraphStyle: paragraph,
    ]).width
    return min(maxTextWidth, max(28, ceil(measured) + 2))
  }

  /// Exact synchronous CJK-aware text height using TextKit (zero 1-frame lag, zero hollow void).
  private var contentHeight: CGFloat {
    guard !utterance.isEmpty, textWidth > 0 else { return 0 }
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = lineSpacing
    paragraph.lineBreakMode = .byWordWrapping
    let storage = NSTextStorage(
      string: utterance,
      attributes: [.font: nsFont, .paragraphStyle: paragraph]
    )
    let container = NSTextContainer(
      size: NSSize(width: max(20, textWidth - 2), height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    let layout = NSLayoutManager()
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    layout.ensureLayout(for: container)
    let used = layout.usedRect(for: container)
    return max(20, ceil(used.height))
  }

  private var isMultiLine: Bool {
    contentHeight > 26
  }

  private var overflow: Bool {
    contentHeight > compactMaxHeight + 2
  }

  private var expanded: Bool {
    overflow && (pointer.inside || pointer.scrollRequestedExpand || pinned)
  }

  private var activeScrollHeight: CGFloat {
    if expanded {
      return min(expandedMaxHeight, contentHeight + 8)
    } else {
      return min(compactMaxHeight, contentHeight + 2)
    }
  }

  private var capsuleCornerRadius: CGFloat {
    if isWaterdrop || isNotice { return 18 }
    if !isMultiLine && !editing && !(isReviewing && !state.message.isEmpty) { return 20 }
    return MurmurRadius.capsuleMultiLine
  }

  private var leadingGlyphWidth: CGFloat {
    let barsWidth: CGFloat = 7 * 2.5 + 6 * 2.5  // 32.5pt
    return showsHandsFreeDot ? (11 + 6 + barsWidth) : barsWidth
  }

  private var expandedFooterWidth: CGFloat {
    let trailingExtra: CGFloat = state.clipboardRoute ? 22 : 0
    return leadingGlyphWidth + 10 + textWidth + trailingExtra
  }

  var body: some View {
    GlassEffectContainer(spacing: 4) {
      VStack(alignment: .center, spacing: 10) {
        HStack(alignment: .center, spacing: 10) {
          mainCapsule

          if pointer.inside && state.phase == .listening && !state.handsFree {
            lockHandsFreeButton
              .transition(.scale(scale: 0.72).combined(with: .opacity))
          }
        }

        if isReviewing {
          reviewSatelliteDock
            .transition(.move(edge: .top).combined(with: .opacity))
        }
      }
    }
    .animation(.spring(duration: 0.28, bounce: 0.14), value: expanded)
    .animation(.spring(duration: 0.26, bounce: 0.16), value: pointer.inside)
    .animation(.spring(duration: 0.28, bounce: 0.14), value: state.phase)
    .animation(.spring(duration: 0.26, bounce: 0.12), value: editing)
    .animation(.spring(duration: 0.28, bounce: 0.14), value: isWaterdrop)
    .padding(CapsulePanel.shadowMargin)
    .fixedSize()
    .background(
      GeometryReader { proxy in
        Color.clear
          .onAppear { state.panel?.fit(proxy.size) }
          .onChange(of: proxy.size) { _, newSize in state.panel?.fit(newSize) }
      }
    )
    .onChange(of: state.phase) { _, newPhase in
      if newPhase == .idle {
        pinned = false
        pointer.inside = false
        pointer.scrollRequestedExpand = false
        copiedFeedback = false
        if editing { endEditing() }
      }
    }
  }

  // MARK: - Native macOS 26 Liquid Glass Main Capsule
  @ViewBuilder
  private var mainCapsule: some View {
    let shape = RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous)
    let content = VStack(alignment: .leading, spacing: 6) {
      if case .notice(let kind) = state.phase {
        noticeContent(kind)
      } else if showsEmptyReviewError && !editing {
        HStack(alignment: .center, spacing: MurmurSpace.sm) {
          Image(systemName: "exclamationmark.circle.fill")
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.orange)
          Text(state.message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 280, alignment: .leading)
        }
        .frame(minHeight: 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("听写异常：\(state.message)")
      } else if isWaterdrop {
        HStack(alignment: .center, spacing: 7) {
          if showsHandsFreeDot {
            HandsFreeRecordDot()
              .transition(.scale(scale: 0.5).combined(with: .opacity))
          }
          voiceBars
        }
        .frame(minWidth: showsHandsFreeDot ? 54 : 44)
        .frame(height: 18)
      } else {
        HStack(alignment: isMultiLine && !editing ? .top : .center, spacing: 10) {
          if !editing {
            HStack(alignment: .center, spacing: 6) {
              if showsHandsFreeDot {
                HandsFreeRecordDot()
                  .transition(.scale(scale: 0.5).combined(with: .opacity))
              }
              voiceBars
            }
            .padding(.top, isMultiLine ? 2 : 0)
          }

          if editing {
            TextEditor(text: $replacement)
              .font(.system(size: fontSize))
              .lineSpacing(lineSpacing)
              .scrollContentBackground(.hidden)
              .padding(6)
              .frame(width: 320, height: 96)
              .background(
                MurmurColor.recessedSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
              )
              .focused($editorFocused)
              .accessibilityLabel("修改待核对稿")
          } else if !utterance.isEmpty {
            transcriptContent
          }

          if !editing {
            trailingIndicator
              .padding(.top, isMultiLine ? 3 : 0)
          }
        }

        if isReviewing && !utterance.isEmpty && !state.message.isEmpty && !editing {
          HStack(spacing: 5) {
            Image(systemName: "exclamationmark.circle.fill")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(.orange)
            Text(state.message)
              .font(.system(size: 11.5, weight: .regular))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
          .padding(.leading, leadingGlyphWidth + 10)
          .frame(maxWidth: max(180, leadingGlyphWidth + 10 + textWidth), alignment: .leading)
          .help(state.message)
          .accessibilityElement(children: .combine)
          .accessibilityLabel("待核对原因：\(state.message)")
        }

        if expanded && !editing {
          Divider().opacity(0.22)
          HStack(spacing: MurmurSpace.sm) {
            Text(utterance.suffix(42))
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.head)
              .frame(maxWidth: .infinity, alignment: .leading)
            Button {
              pinned.toggle()
            } label: {
              Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .keyboardFocusShape(Circle())
            .help(pinned ? "取消固定" : "固定展开")
            .accessibilityLabel(pinned ? "取消固定展开" : "固定展开")
            .accessibilityAddTraits(pinned ? .isSelected : [])
          }
          .frame(width: expandedFooterWidth)
        }
      }
    }
    .padding(.leading, isWaterdrop || isNotice ? 14 : 14)
    .padding(.trailing, isWaterdrop || isNotice ? 14 : 16)
    .padding(.vertical, isWaterdrop || isNotice ? 9 : 10)

    if isNotice {
      content
        .glassEffect(.regular.interactive(), in: Capsule())
        .glassEffectID("capsule", in: glassNS)
        .glassEffectTransition(.matchedGeometry)
    } else {
      content
        .glassEffect(.regular, in: shape)
        .glassEffectID("capsule", in: glassNS)
        .glassEffectTransition(.matchedGeometry)
    }
  }

  private var voiceBars: some View {
    let liveWave = state.phase == .listening
    return FluidVoiceMark(
      bands: liveWave ? state.bands : [0.16, 0.30, 0.44, 0.56, 0.44, 0.30, 0.16],
      level: liveWave ? state.level : 0.14,
      active: liveWave,
      finalizing: state.phase == .finalizing || state.phase == .delivering,
      handsFree: liveWave && state.handsFree,
      smart: state.mode.isSmart,
      barCount: 7,
      barWidth: 2.5,
      barSpacing: 2.5,
      height: 16
    )
  }

  // MARK: - Native Vibrancy Transcript Content
  @ViewBuilder
  private var transcriptContent: some View {
    let styledText =
      Text(
        "\(Text(state.final).foregroundStyle(.primary))\(Text(state.interim).foregroundStyle(.secondary))"
      )
      .font(.system(size: fontSize, weight: .regular))
      .lineSpacing(lineSpacing)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: textWidth, alignment: .leading)

    if overflow {
      ScrollViewReader { scroll in
        ScrollView(.vertical) {
          VStack(alignment: .leading, spacing: 0) {
            styledText
              .padding(.vertical, expanded ? 3 : 1)
            Color.clear.frame(height: 1).id("tail")
          }
        }
        .scrollIndicators(expanded ? .automatic : .hidden)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .frame(width: textWidth, height: activeScrollHeight)
        .mask {
          if !expanded {
            LinearGradient(
              stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .white, location: 0.16),
                .init(color: .white, location: 1.0),
              ],
              startPoint: .top,
              endPoint: .bottom
            )
          } else {
            Color.white
          }
        }
        .onAppear { scroll.scrollTo("tail", anchor: .bottom) }
        .onChange(of: utterance) { _, _ in
          if !expanded { scroll.scrollTo("tail", anchor: .bottom) }
        }
        .onChange(of: expanded) { _, isExpanded in
          if !isExpanded { scroll.scrollTo("tail", anchor: .bottom) }
        }
      }
      .contentShape(Rectangle())
      .onTapGesture { pinned.toggle() }
      .accessibilityHint("轻点固定或取消固定长稿展开")
    } else {
      styledText
    }
  }

  @ViewBuilder
  private var trailingIndicator: some View {
    if state.clipboardRoute {
      Image(systemName: state.phase == .success ? "checkmark" : "doc.on.clipboard")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(state.phase == .success ? Color.accentColor : Color.secondary)
        .contentTransition(.symbolEffect(.replace.downUp))
        .accessibilityLabel(state.phase == .success ? "已拷贝" : "交付到剪贴板")
    }
  }

  private func noticeContent(_ kind: NoticeKind) -> some View {
    let icon: String =
      switch kind {
      case .missingKey: "key.slash.fill"
      case .missingMic: "mic.slash.fill"
      case .missingAccessibility: "hand.raised.slash.fill"
      }
    let shortLabel: String =
      switch kind {
      case .missingKey: "未配置 API 密钥"
      case .missingMic: "需允许麦克风"
      case .missingAccessibility: "需允许辅助功能"
      }
    let tip: String =
      switch kind {
      case .missingKey: "打开设置配置 Gemini API 密钥"
      case .missingMic: "打开设置允许麦克风权限"
      case .missingAccessibility: "打开设置允许辅助功能权限"
      }
    return Button {
      state.panel?.onOpenSettings?()
      state.cancel()
    } label: {
      HStack(spacing: 7) {
        Image(systemName: icon)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.orange)
        Text(shortLabel)
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.primary)
        Image(systemName: "chevron.right")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .frame(height: 18)
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .keyboardFocusShape(Capsule())
    .help(tip)
    .accessibilityLabel(tip)
    .accessibilityHint("点击打开设置")
  }

  private var lockHandsFreeButton: some View {
    Button {
      state.lockedDuringPress = true
      state.handsFree = true
      SoundEffects.shared.play(.lockHandsFree, enabled: state.soundEnabled)
      VoiceOverAnnouncer.announce("已锁定免提听写")
    } label: {
      Image(systemName: "lock.open.fill")
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.primary)
        .frame(width: 36, height: 36)
    }
    .buttonStyle(.plain)
    .keyboardFocusShape(Circle())
    .glassEffect(.regular.interactive(), in: Circle())
    .glassEffectID("lock", in: glassNS)
    .glassEffectTransition(.matchedGeometry)
    .help("锁定免提")
    .accessibilityLabel("锁定免提")
  }

  // MARK: - Review Unified Action Pill + Independent Dismiss Orb (Clear Hierarchy)
  private var reviewSatelliteDock: some View {
    HStack(spacing: MurmurSpace.sm) {
      if editing {
        HStack(spacing: 0) {
          Button {
            endEditing()
          } label: {
            Text("取消")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 12)
              .frame(height: 32)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Capsule())
          .keyboardShortcut(.cancelAction)
          .help("取消 (Esc)")
          .accessibilityLabel("取消修改")

          pillDivider

          Button {
            guard let id = state.reviewID else { return }
            state.editDraft(id, text: replacement)
            endEditing()
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .semibold))
              Text("保存")
                .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 13)
            .frame(height: 32)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Capsule())
          .keyboardShortcut(.return, modifiers: .command)
          .disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .help("保存 (⌘↩)")
          .accessibilityLabel("保存修改")
        }
        .glassEffect(.regular.interactive(), in: Capsule())
        .glassEffectID("reviewActions", in: glassNS)
        .glassEffectTransition(.matchedGeometry)
      } else {
        // Primary fused Liquid Glass action capsule
        HStack(spacing: 0) {
          if !utterance.isEmpty {
            Button {
              guard state.clipboard.write(utterance) != nil else { return }
              SoundEffects.shared.play(.copied, enabled: state.soundEnabled)
              VoiceOverAnnouncer.announce("已拷贝到剪贴板")
              copiedFeedback = true
              let token = state.generation
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if state.generation == token { state.cancel() }
              }
            } label: {
              HStack(spacing: 5) {
                Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                  .font(.system(size: 11.5, weight: .semibold))
                  .contentTransition(.symbolEffect(.replace))
                Text(copiedFeedback ? "已拷贝" : "拷贝")
                  .font(.system(size: 12, weight: .semibold))
              }
              .foregroundStyle(copiedFeedback ? Color.accentColor : Color.primary)
              .padding(.leading, 13)
              .padding(.trailing, 11)
              .frame(height: 32)
            }
            .buttonStyle(.plain)
            .keyboardFocusShape(Capsule())
            .help("拷贝到剪贴板")
            .accessibilityLabel(copiedFeedback ? "已拷贝" : "拷贝")

            pillDivider
          } else if showsEmptyReviewError {
            Button {
              state.panel?.onOpenSettings?()
              state.cancel()
            } label: {
              HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3")
                  .font(.system(size: 11.5, weight: .semibold))
                Text("去设置")
                  .font(.system(size: 12, weight: .semibold))
              }
              .foregroundStyle(.primary)
              .padding(.leading, 13)
              .padding(.trailing, 11)
              .frame(height: 32)
            }
            .buttonStyle(.plain)
            .keyboardFocusShape(Capsule())
            .help("打开设置排查密钥或权限")
            .accessibilityLabel("去设置")

            pillDivider
          }

          Button {
            state.begin(resume: true)
            state.handsFree = true
          } label: {
            Image(systemName: "mic.badge.plus")
              .font(.system(size: 12.5, weight: .medium))
              .foregroundStyle(.primary)
              .frame(width: 34, height: 32)
          }
          .buttonStyle(.plain)
          .keyboardFocusShape(Capsule())
          .help(utterance.isEmpty ? "重试听写" : "续说")
          .accessibilityLabel(utterance.isEmpty ? "重试听写" : "续说")

          if state.reviewID != nil {
            pillDivider

            Button {
              replacement = utterance
              editing = true
              state.panel?.editingDraft = true
              state.panel?.makeKey()
              DispatchQueue.main.async { editorFocused = true }
            } label: {
              Image(systemName: "pencil")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 32)
            }
            .buttonStyle(.plain)
            .keyboardFocusShape(Capsule())
            .help("修改")
            .accessibilityLabel("修改待核对稿")
          }
        }
        .glassEffect(.regular.interactive(), in: Capsule())
        .glassEffectID("reviewActions", in: glassNS)
        .glassEffectTransition(.matchedGeometry)

        // Independent dismiss orb
        Button {
          state.cancel()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .keyboardFocusShape(Circle())
        .glassEffect(.regular.interactive(), in: Circle())
        .glassEffectID("reviewClose", in: glassNS)
        .glassEffectTransition(.matchedGeometry)
        .help("关闭")
        .accessibilityLabel("关闭")
      }
    }
  }

  private var pillDivider: some View {
    Rectangle()
      .fill(Color.primary.opacity(0.12))
      .frame(width: 0.5, height: 14)
  }

  private func endEditing() {
    editorFocused = false
    editing = false
    state.panel?.resignKey()
    state.panel?.editingDraft = false
  }
}
