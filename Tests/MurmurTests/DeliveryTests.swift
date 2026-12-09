import AppKit
import XCTest

@testable import Murmur

final class DeliveryTests: XCTestCase {
  @MainActor
  static func withIsolatedState(_ body: (Coordinator) -> Void) {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let board = NSPasteboard.withUniqueName()
    defer {
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
    }
    let coordinator = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    coordinator.soundEnabled = false
    defer { coordinator.cancel() }
    body(coordinator)
  }

  @MainActor
  func withState(_ body: (Coordinator) -> Void) { Self.withIsolatedState(body) }

  @MainActor
  func testFocusRequiresSameWindowAndFieldAndRejectsSecureInput() {
    let element = AXUIElementCreateApplication(12345)
    let original = FocusSnapshot(
      field: element, app: 12345, bundleID: nil, strategy: .blindPaste,
      initialValueLength: nil, window: element)
    var other = original
    XCTAssertTrue(original.matches(field: element, window: other.window))
    other.window = AXUIElementCreateApplication(12346)
    XCTAssertFalse(original.matches(field: element, window: other.window))
    XCTAssertFalse(original.verifyInsertion(expected: nil, insertedText: "未确认"))
    XCTAssertTrue(
      FocusSnapshot.isProtected(role: "AXSecureTextField", subrole: "", protectedContent: false))
    XCTAssertTrue(
      FocusSnapshot.isProtected(
        role: "AXTextField", subrole: "AXSecureTextField", protectedContent: false))
    XCTAssertTrue(FocusSnapshot.isProtected(role: "AXGroup", subrole: "", protectedContent: true))
    XCTAssertFalse(
      FocusSnapshot.isProtected(role: "AXTextArea", subrole: "", protectedContent: false))
  }

  @MainActor
  func testNativeInsertionMustMatchEntireExpectedReplacement() {
    XCTAssertTrue(FocusSnapshot.insertionMatches("开头\r\n🧑‍💻结尾", expected: "开头\n🧑‍💻结尾"))
    XCTAssertFalse(FocusSnapshot.insertionMatches("先别上线，还需要确认", expected: "先别上线，还需要确认权限"))
    XCTAssertFalse(FocusSnapshot.insertionMatches("用户原文", expected: nil))
  }

  @MainActor
  func testPartiallyDamagedLegacyHistoryMigratesOnceAndHonorsCreationDate() throws {
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    let board = NSPasteboard.withUniqueName()
    defer {
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
    }
    let old: [[String: Any]] = [
      ["text": "留存", "destination": "待核对"],
      ["text": 5, "destination": "待核对"],
      [
        "text": "过期", "destination": "已拷贝",
        "createdAt": Date.distantPast.timeIntervalSinceReferenceDate,
      ],
    ]
    defaults.set(try JSONSerialization.data(withJSONObject: old), forKey: "drafts")
    let state = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    XCTAssertEqual(state.drafts.map(\.text), ["留存"])
    let reopened = Coordinator(defaults: defaults, clipboard: state.clipboard)
    XCTAssertEqual(state.drafts, reopened.drafts)
  }

  @MainActor
  func testOnlyInterruptedRecordingEnginePreservesItsTail() {
    withState { state in
      let capture = AudioCapture()
      let former = AudioCapture()
      state.capture = capture
      state.phase = .listening
      state.final = "原稿"
      state.interim = "尾句"
      state.audioConfigurationChanged(former.engine)
      XCTAssertEqual(state.phase, .listening)
      state.audioConfigurationChanged(capture.engine)
      XCTAssertEqual(state.phase, .review)
      XCTAssertEqual(state.drafts.first?.text, "原稿尾句")
      XCTAssertNil(state.capture)
      XCTAssertNil(state.clipboard.board.string(forType: .string))
    }
  }

  @MainActor
  func testTerminationPreservesUnfinishedTextWithoutDeliveryOrDuplication() {
    withState { state in
      state.phase = .listening
      state.final = "未完成"
      state.interim = "的尾句"
      state.shutdown()
      state.shutdown()
      XCTAssertEqual(state.drafts.map(\.text), ["未完成的尾句"])
      XCTAssertEqual(state.drafts.first?.destination, .review)
      XCTAssertNil(state.clipboard.board.string(forType: .string))
    }
  }

  @MainActor
  func testMultiItemSnapshotAndExternalCopyDuringDelayedRestore() {
    withState { state in
      let board = state.clipboard.board
      let items = ["一", "二"].map { value in
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        return item
      }
      XCTAssertTrue(board.writeObjects(items))
      let first = state.clipboard.write("识别稿")
      XCTAssertNotNil(first)
      state.clipboard.restore(ifOwnedBy: first)
      XCTAssertEqual(board.pasteboardItems?.compactMap { $0.string(forType: .string) }, ["一", "二"])
      let second = state.clipboard.write("第二稿")
      board.clearContents()
      board.setString("用户的新复制", forType: .string)
      state.clipboard.restore(ifOwnedBy: second)
      XCTAssertEqual(board.string(forType: .string), "用户的新复制")
    }
  }

  @MainActor
  func testLegacyDeliveredSlotLimitAppliesOnLaunchBeforeNextRecording() {
    withState { state in
      let history = (0..<6).map { Draft(text: String($0), destination: .cursor, mode: .smart) }
      state.defaults.set(try? JSONEncoder().encode(history), forKey: "drafts")
      let restored = Coordinator(defaults: state.defaults, clipboard: state.clipboard)
      XCTAssertEqual(restored.drafts.map(\.text), ["0", "1", "2"])
    }
  }

  @MainActor
  func testClearDuringReviewAlsoClearsEditableAndVisibleText() {
    withState { state in
      state.final = "草稿"
      state.enterReview("收音中断")
      state.clearDrafts()
      XCTAssertNil(state.reviewID)
      XCTAssertTrue(state.final.isEmpty)
      XCTAssertTrue(state.drafts.isEmpty)
      XCTAssertEqual(state.phase, .idle)
    }
  }

  @MainActor
  func testSoundCuesAreBoundedMonoPCMWithSilentEdges() {
    for cue in SoundCue.allCases {
      let wav = SoundEffects.synthesize(cue)
      XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
      let payload = wav.dropFirst(44)
      XCTAssertTrue(payload.count.isMultiple(of: 2))
      XCTAssertEqual(Array(payload.prefix(2)), [0, 0])
      XCTAssertEqual(Array(payload.suffix(2)), [0, 0])
      XCTAssertTrue(payload.contains { $0 != 0 })
    }
  }

  @MainActor
  func testSwitchAwayAndBackKeepsClipboardDestination() {
    withState { state in
      let externalPid: pid_t = 999_991
      state.phase = .listening
      state.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(externalPid),
        app: externalPid,
        bundleID: "com.example.editor",
        strategy: .blindPaste,
        initialValueLength: nil
      )
      state.applicationActivated(externalPid)
      XCTAssertNotNil(state.focus)
      state.applicationActivated(externalPid + 1)
      state.applicationActivated(externalPid)
      XCTAssertNil(state.focus)
      XCTAssertTrue(state.clipboardRoute)
    }
  }

  @MainActor
  func testLateTranscriptPreservesNewCopy() {
    withState { state in
      state.final = "先别上线"
      state.phase = .listening
      state.finish()
      state.clipboard.board.clearContents()
      state.clipboard.board.setString("用户的新复制", forType: .string)
      state.deliver()
      XCTAssertEqual(state.clipboard.board.string(forType: .string), "用户的新复制")
      XCTAssertEqual(state.drafts.first?.text, "先别上线")
      XCTAssertEqual(state.drafts.first?.destination, .saved)
    }
  }

  @MainActor
  func testInterruptedTailSurvivesShortMessagesAndRelaunch() {
    withState { state in
      state.final = "我改一下，"
      state.interim = "百分之五十"
      state.enterReview("连接中断")
      state.cancel()
      for n in 1...4 { state.store("短句 \(n)", .cursor) }
      let restored = Coordinator(defaults: state.defaults, clipboard: state.clipboard)
      XCTAssertEqual(restored.drafts.filter(\.isReview).map(\.text), ["我改一下，百分之五十"])
      XCTAssertEqual(restored.drafts.filter { !$0.isReview }.map(\.text), ["短句 4", "短句 3", "短句 2"])
    }
  }

  @MainActor
  func testOverflowWaitsForDecisionAcrossLaunches() {
    withState { state in
      for text in ["第一稿", "第二稿", "第三稿"] {
        state.store(text, .review)
        state.cancel()
      }
      let restored = Coordinator(defaults: state.defaults, clipboard: state.clipboard)
      XCTAssertEqual(restored.holdingOverflow?.text, "第三稿")
      XCTAssertEqual(restored.drafts.map(\.text), ["第二稿", "第一稿"])
      restored.resolveOverflow(copyOld: true)
      XCTAssertEqual(state.clipboard.board.string(forType: .string), "第一稿")
      let reopened = Coordinator(defaults: state.defaults, clipboard: state.clipboard)
      XCTAssertNil(reopened.holdingOverflow)
      XCTAssertEqual(reopened.drafts.map(\.text), ["第三稿", "第二稿"])
    }
  }

  @MainActor
  func testLegacyHistoryAndExpiredReviewSlot() throws {
    withState { state in
      let old = Draft(text: "旧格式记录", destination: .review, mode: .verbatim)
      state.defaults.set(try? JSONEncoder().encode([old]), forKey: "drafts")
      let restored = Coordinator(defaults: state.defaults, clipboard: state.clipboard)
      XCTAssertEqual(restored.drafts.first?.id, old.id)
      restored.store("昨天的第二段", .review)
      restored.cancel()
      restored.store("今天的第三段", .review)
      restored.drafts[1].date = Date().addingTimeInterval(-86_401)
      restored.prune()
      XCTAssertNil(restored.holdingOverflow)
      XCTAssertEqual(restored.drafts.map(\.text), ["今天的第三段", "昨天的第二段"])
    }
  }

  @MainActor
  func testDelayedRestoreCannotUndoNewerCopyFromMurmur() {
    withState { state in
      let clipboard = state.clipboard
      clipboard.board.setString("原始内容", forType: .string)
      guard let first = clipboard.write("用于粘贴的听写稿") else {
        return XCTFail("无法写入测试剪贴板")
      }
      clipboard.write("刚从历史记录拷贝的内容")
      clipboard.restore(ifOwnedBy: first)
      XCTAssertEqual(clipboard.board.string(forType: .string), "刚从历史记录拷贝的内容")
      XCTAssertNil(clipboard.write("迟到的文字", ifUnchangedSince: first))
      XCTAssertTrue(clipboard.restorable)
    }
  }

  @MainActor
  func testRestorationPreservesMultiplePasteboardTypes() {
    withState { state in
      let board = state.clipboard.board
      let custom = NSPasteboard.PasteboardType("app.murmur.test-data")
      let item = NSPasteboardItem()
      item.setData(Data([0, 1, 255]), forType: custom)
      item.setString("原文", forType: .string)
      board.writeObjects([item])
      state.final = "听写"
      state.closingCount = board.changeCount
      state.deliver()
      XCTAssertEqual(board.string(forType: .string), "听写")
      state.clipboard.restore()
      XCTAssertEqual(board.data(forType: custom), Data([0, 1, 255]))
      XCTAssertEqual(board.string(forType: .string), "原文")
      XCTAssertFalse(state.clipboard.restorable)
    }
  }

  @MainActor
  func testClearDeliveredPreservesReviewDraftsAndOverflow() {
    withState { state in
      state.store("已交付历史一", .cursor)
      state.store("已交付历史二", .clipboard)
      state.store("待核对草稿一", .review)
      state.reviewID = nil
      state.store("待核对草稿二", .review)
      state.reviewID = nil
      state.store("待核对溢出三", .review)
      XCTAssertEqual(state.drafts.filter { !$0.isReview }.count, 2)
      XCTAssertEqual(state.drafts.filter(\.isReview).count, 2)
      XCTAssertEqual(state.holdingOverflow?.text, "待核对溢出三")

      state.clearDeliveredDrafts()

      XCTAssertTrue(state.drafts.filter { !$0.isReview }.isEmpty)
      XCTAssertEqual(state.drafts.filter(\.isReview).map(\.text), ["待核对草稿二", "待核对草稿一"])
      XCTAssertEqual(state.holdingOverflow?.text, "待核对溢出三")
    }
  }
}
