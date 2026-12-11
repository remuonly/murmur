import AppKit

/// Immutable read-only snapshot of prior pasteboard items captured BEFORE mutating the clipboard
/// so callers can re-verify focus/generation/changeCount after potentially slow promised-data reads (Gate 2).
@MainActor
struct ClipboardSnapshot {
  let initialChangeCount: Int
  let items: [NSPasteboardItem]
}

@MainActor
final class ClipboardVault {
  let board: NSPasteboard
  /// Optional instrumentation hook invoked whenever the vault queries or mutates the pasteboard.
  var onPasteboardAccess: (() -> Void)?
  /// Optional test-only hook invoked immediately BEFORE `board.clearContents()` inside `restore`
  /// to exercise macOS's non-atomic check->clear pasteboard interleave deterministically (nil in prod).
  var onBeforeRestoreClearForTesting: (() -> Void)?
  private var savedItems: [NSPasteboardItem] = []
  private var ownedGeneration = -1

  init(board: NSPasteboard = .general) {
    self.board = board
  }

  func currentChangeCount() -> Int {
    onPasteboardAccess?()
    return board.changeCount
  }

  var restorable: Bool {
    ownedGeneration != -1 && ownedGeneration == currentChangeCount()
  }

  /// Stage 1 (Read-Only): Snapshots existing pasteboard items WITHOUT mutating `board`.
  /// Returns `nil` if `expected` no longer matches `board.changeCount` or any item fails to read.
  func prepareSnapshot(ifUnchangedSince expected: Int? = nil) -> ClipboardSnapshot? {
    let initial = currentChangeCount()
    guard expected == nil || expected == initial else { return nil }

    var snapshot = [NSPasteboardItem]()
    for item in board.pasteboardItems ?? [] {
      let copy = NSPasteboardItem()
      for type in item.types {
        guard let data = item.data(forType: type), copy.setData(data, forType: type)
        else { return nil }
      }
      snapshot.append(copy)
    }

    guard board.changeCount == initial else { return nil }
    return ClipboardSnapshot(initialChangeCount: initial, items: snapshot)
  }

  /// Stage 2 (Atomic Write): Writes `text` ONLY if `board.changeCount` still equals
  /// `snapshot.initialChangeCount` (and optional `expectedChangeCount`). Validates strict `+1`
  /// generation continuity across `clearContents()` and post-write stability before returning the
  /// owned generation. Note: AppKit `NSPasteboard` has no cross-process atomic CAS clear primitive;
  /// strict `+1` verification detects any interleaved write at `clearContents()` and refuses to
  /// grant ownership when a sequence jump (`> +1`) occurs.
  @discardableResult
  func commitWrite(
    _ text: String,
    snapshot: ClipboardSnapshot,
    expectedChangeCount: Int? = nil
  ) -> Int? {
    let expected = expectedChangeCount ?? snapshot.initialChangeCount
    guard board.changeCount == snapshot.initialChangeCount, board.changeCount == expected else {
      return nil
    }

    let newGeneration = board.clearContents()
    savedItems = snapshot.items
    ownedGeneration = newGeneration
    guard newGeneration == expected + 1,
      board.changeCount == newGeneration,
      board.setString(text, forType: .string),
      board.changeCount == newGeneration
    else {
      _ = restore(ifOwnedBy: newGeneration)
      return nil
    }
    return ownedGeneration
  }

  /// Convenience one-step snapshot + write (preserved for existing callers & unit tests).
  @discardableResult
  func write(_ text: String, ifUnchangedSince expected: Int? = nil) -> Int? {
    guard let snapshot = prepareSnapshot(ifUnchangedSince: expected) else { return nil }
    return commitWrite(text, snapshot: snapshot, expectedChangeCount: expected)
  }

  /// Explicit user-triggered copy: writes directly to the pasteboard and drops any prior snapshot
  /// so the app never silently retains previous clipboard payloads.
  @discardableResult
  func writeDirect(_ text: String) -> Bool {
    savedItems.removeAll()
    ownedGeneration = -1
    board.clearContents()
    return board.setString(text, forType: .string)
  }

  /// Restores the saved snapshot ONLY when this vault still holds exclusive ownership of
  /// `board.changeCount`. Returns the post-restore `board.changeCount` **iff** the full
  /// `ownedGeneration -> clearContents() -> writeObjects()` roundtrip advanced `changeCount` by
  /// strictly `+1` (`restoredGeneration == previousOwner + 1`) with zero external pasteboard
  /// mutations; returns `nil` whenever any sequence jump (e.g. `2 -> 3 -> 4`) or post-clear
  /// external write occurs.
  ///
  /// Platform boundary: macOS AppKit `NSPasteboard` does not expose an atomic compare-and-swap
  /// clear syscall, so a cross-process write arriving strictly between `guard restorable` and
  /// `board.clearContents()` cannot be prevented at the OS layer once `clearContents()` executes,
  /// but IS deterministically detected via `restoredGeneration != previousOwner + 1` so Murmur
  /// never mints a trusted retry baseline after a sequence jump (Gate 2).
  @discardableResult
  func restore(ifOwnedBy owner: Int? = nil) -> Int? {
    // If another app/user already wrote newer clipboard content, release our saved snapshot
    // immediately and NEVER overwrite the newer clipboard (Gate 2).
    if ownedGeneration != -1 && board.changeCount != ownedGeneration {
      savedItems.removeAll()
      ownedGeneration = -1
      return nil
    }
    let previousOwner = ownedGeneration
    guard restorable, owner == nil || owner == previousOwner else { return nil }
    onBeforeRestoreClearForTesting?()
    let restoredGeneration = board.clearContents()
    ownedGeneration = restoredGeneration
    let uninterruptedBeforeClear = (restoredGeneration == previousOwner + 1)
    if !savedItems.isEmpty {
      guard board.changeCount == restoredGeneration, board.writeObjects(savedItems),
        board.changeCount == restoredGeneration
      else {
        savedItems.removeAll()
        ownedGeneration = -1
        return nil
      }
    } else if board.changeCount != restoredGeneration {
      savedItems.removeAll()
      ownedGeneration = -1
      return nil
    }
    savedItems.removeAll()
    ownedGeneration = -1
    return uninterruptedBeforeClear ? restoredGeneration : nil
  }
}
