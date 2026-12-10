import AppKit

@MainActor
final class ClipboardVault {
  let board: NSPasteboard
  private var savedItems: [NSPasteboardItem] = []
  private var ownedGeneration = -1

  init(board: NSPasteboard = .general) {
    self.board = board
  }

  var restorable: Bool {
    ownedGeneration == board.changeCount
  }

  @discardableResult
  func write(_ text: String, ifUnchangedSince expected: Int? = nil) -> Int? {
    let initial = board.changeCount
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

    let newGeneration = board.clearContents()
    savedItems = snapshot
    ownedGeneration = newGeneration
    guard board.changeCount == newGeneration, board.setString(text, forType: .string),
      board.changeCount == newGeneration
    else {
      restore(ifOwnedBy: newGeneration)
      return nil
    }
    return ownedGeneration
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

  func restore(ifOwnedBy owner: Int? = nil) {
    guard restorable, owner == nil || owner == ownedGeneration else { return }
    ownedGeneration = board.clearContents()
    if !savedItems.isEmpty {
      guard board.changeCount == ownedGeneration, board.writeObjects(savedItems) else { return }
    }
    savedItems.removeAll()
    ownedGeneration = -1
  }
}
