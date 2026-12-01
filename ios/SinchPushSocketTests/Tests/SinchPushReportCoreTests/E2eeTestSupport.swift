import CryptoKit
import Foundation
import XCTest

@testable import SinchPushReportCore

/// `testdata/e2ee/vectors.v1.json`, read at test time (never hard-coded, never skipped: the file is tracked
/// in this repository, see `testdata/e2ee/VECTORS_PIN.md`). `E2EE_VECTORS` overrides the path.
enum E2eeVectors {
  private static let relative = "testdata/e2ee/vectors.v1.json"

  static let root: [String: Any] = {
    guard let url = locate() else {
      fatalError("E2EE vectors not found (looked for \(relative) above \(#filePath)); set E2EE_VECTORS")
    }
    let data = try! Data(contentsOf: url)
    // NOTE: JSONDecoder, not JSONSerialization: JSONSerialization drops a leading U+FEFF from string values, so
    // `proto_bom_title` would expect "Hello" and let a BOM-stripping opener pass (testdata/e2ee/README.md, H7).
    return try! JSONDecoder().decode(AnyJSON.self, from: data).value as! [String: Any]
  }()

  private static func locate() -> URL? {
    if let override = ProcessInfo.processInfo.environment["E2EE_VECTORS"] {
      let url = URL(fileURLWithPath: override)
      return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    while true {
      let candidate = directory.appendingPathComponent(relative)
      if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
      let parent = directory.deletingLastPathComponent()
      if parent.path == directory.path { return nil }
      directory = parent
    }
  }

  static func rows(_ section: String) -> [[String: Any]] { root[section] as! [[String: Any]] }
  static func object(_ section: String) -> [String: Any] { root[section] as! [String: Any] }
  static var now: Int64 { (root["now_unix_seconds"] as! NSNumber).int64Value }

  static func key(_ name: String) -> [String: Any] {
    rows("keys").first { $0["name"] as? String == name }!
  }
}

extension Dictionary where Key == String, Value == Any {
  func str(_ name: String) -> String { self[name] as! String }
  func int64(_ name: String) -> Int64 { (self[name] as! NSNumber).int64Value }
  func strings(_ name: String) -> [String] { self[name] as! [String] }
}

extension String {
  var hexBytes: [UInt8] {
    var out = [UInt8]()
    var index = startIndex
    while index < endIndex {
      let next = self.index(index, offsetBy: 2)
      out.append(UInt8(self[index..<next], radix: 16)!)
      index = next
    }
    return out
  }
}

extension Array where Element == UInt8 {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Hand-built `SealedContent` bytes, including the ones a stock encoder would never write.
enum Proto {
  static func varint(_ value: UInt64) -> [UInt8] {
    var out = [UInt8]()
    var v = value
    while true {
      if v >> 7 == 0 {
        out.append(UInt8(v))
        break
      }
      out.append(UInt8(v & 0x7F) | 0x80)
      v >>= 7
    }
    return out
  }

  static func tag(_ field: Int, _ wireType: Int) -> [UInt8] { varint(UInt64(field) << 3 | UInt64(wireType)) }

  static func len(_ field: Int, _ payload: [UInt8]) -> [UInt8] {
    tag(field, 2) + varint(UInt64(payload.count)) + payload
  }

  static func string(_ field: Int, _ value: String) -> [UInt8] { len(field, Array(value.utf8)) }

  static func int64(_ field: Int, _ value: Int64) -> [UInt8] { tag(field, 0) + varint(UInt64(bitPattern: value)) }

  static func entry(_ key: String?, _ value: String?) -> [UInt8] {
    len(4, (key.map { string(1, $0) } ?? []) + (value.map { string(2, $0) } ?? []))
  }

  static func content(
    title: String = "", body: String = "", imageUrl: String = "", metadata: [String: String] = [:], sealedAt: Int64
  ) -> [UInt8] {
    var out = [UInt8]()
    if !title.isEmpty { out += string(1, title) }
    if !body.isEmpty { out += string(2, body) }
    if !imageUrl.isEmpty { out += string(3, imageUrl) }
    for (k, v) in metadata.sorted(by: { $0.key < $1.key }) { out += entry(k, v) }
    return out + int64(5, sealedAt)
  }
}

/// A test-only sealer: CryptoKit HPKE sender, the E5 header and the E6 `info`, for round trips and forged contents.
@available(iOS 17.0, macOS 14.0, *)
enum TestSealer {
  static func seal(
    publicKey: [UInt8], appId: String, installationId: String, sid: String, plaintext: [UInt8],
    headerKid: [UInt8]? = nil, infoHeader: [UInt8]? = nil
  ) throws -> String {
    let kid = headerKid ?? E2eeHpke.kid(publicKey: publicKey)
    let header: [UInt8] = [1, 1] + kid + [UInt8(sid.utf8.count)] + Array(sid.utf8)
    let info = E2eeInfo.build(appId: appId, installationId: installationId, header: infoHeader ?? header)
    let sealed = try E2eeHpke.seal(publicKey: publicKey, plaintext: plaintext, info: info)
    return E2eeBase64Url.encode(header + sealed.enc + sealed.ciphertext)
  }
}

/// A key reader over a closure: what the vectors and the unit tests hold.
struct ClosureKeys: E2eeKeyReader {
  let read: () -> E2eeHeldKeys
  func heldKeys() -> E2eeHeldKeys { read() }
}

/// The vectors drive the decryptor the way RN's opener used to be driven: text in, the opened content or the error
/// out. A re-read (`checkStaleness: false`) is the decryptor's `reopen`.
struct TestOpener {
  let decryptor: E2eeDecryptor

  init(
    keys: @escaping () -> E2eeHeldKeys, nowSeconds: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
    installationId: @escaping () -> String? = { nil }
  ) {
    decryptor = E2eeDecryptor(keys: ClosureKeys(read: keys), installationId: installationId, nowSeconds: nowSeconds)
  }

  func open(_ text: String, checkStaleness: Bool = true) throws -> E2eeOpened {
    try decryptor.open(source: .apns, payload: [E2eeKeys.enc: text], reopen: !checkStaleness).get()
  }

  func open(envelopeBytes: [UInt8], checkStaleness: Bool = true) throws -> E2eeOpened {
    try decryptor.open(source: .apns, envelope: Data(envelopeBytes), reopen: !checkStaleness).get()
  }
}

/// A fresh directory per test, removed afterwards.
class E2eeDirectoryTestCase: XCTestCase {
  var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    // Undo any chmod a test did so the removal works.
    if let items = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
      for item in items {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.appendingPathComponent(item).path)
      }
    }
    try? FileManager.default.removeItem(at: directory)
  }
}

/// A JSON value decoded with `JSONDecoder` (strings byte-exact), exposed as Foundation types like
/// `JSONSerialization` would: `[String: Any]`, `[Any]`, `String`, `NSNumber`, `NSNull`.
private struct AnyJSON: Decodable {
  let value: Any

  init(from decoder: Decoder) throws {
    if var array = try? decoder.unkeyedContainer() {
      var items: [Any] = []
      while !array.isAtEnd { items.append(try array.decode(AnyJSON.self).value) }
      value = items
      return
    }
    if let object = try? decoder.container(keyedBy: AnyKey.self) {
      var items: [String: Any] = [:]
      for key in object.allKeys { items[key.stringValue] = try object.decode(AnyJSON.self, forKey: key).value }
      value = items
      return
    }
    let single = try decoder.singleValueContainer()
    if single.decodeNil() {
      value = NSNull()
    } else if let bool = try? single.decode(Bool.self) {
      value = NSNumber(value: bool)
    } else if let int = try? single.decode(Int64.self) {
      value = NSNumber(value: int)
    } else if let double = try? single.decode(Double.self) {
      value = NSNumber(value: double)
    } else {
      value = try single.decode(String.self)
    }
  }

  private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }
}
