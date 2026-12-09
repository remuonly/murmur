import Foundation
import Security

enum KeychainStore {
  static let service = "app.murmur.dictation"
  static let account = "Gemini"

  private static var baseQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }

  static func readKey() -> String {
    var request = baseQuery
    request[kSecReturnData as String] = true
    var result: CFTypeRef?
    guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
      let data = result as? Data
    else { return "" }
    return String(decoding: data, as: UTF8.self)
  }

  static func hasKey() -> Bool {
    !readKey().isEmpty
  }

  static func saveKey(_ raw: String) throws {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { throw MurmurError("API Key 不能为空") }
    let attributes = [kSecValueData as String: Data(key.utf8)]
    var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(baseQuery.merging(attributes) { _, b in b } as CFDictionary, nil)
      if status == errSecDuplicateItem {
        status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
      }
    }
    if status != errSecSuccess {
      throw MurmurError("钥匙串写入失败（\(status)）")
    }
  }

  static func deleteKey() {
    SecItemDelete(baseQuery as CFDictionary)
  }
}
