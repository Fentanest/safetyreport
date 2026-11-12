import Foundation
import Darwin

// The C core is linked once by app_file_storage, never copied into this plugin.
@_silgen_name("sr_root_open") func rootOpen(_ p: UnsafePointer<UInt8>, _ n: UInt64, _ h: UnsafeMutablePointer<UInt64>) -> Int32
@_silgen_name("sr_open") func fileOpen(_ r: UInt64, _ p: UnsafePointer<UInt8>, _ n: UInt64, _ mode: UInt32, _ h: UnsafeMutablePointer<UInt64>) -> Int32
@_silgen_name("sr_range") func rangeLock(_ h: UInt64, _ offset: UInt32, _ mode: UInt32) -> Int32
@_silgen_name("sr_close") func fileClose(_ h: UInt64) -> Int32
@_silgen_name("sr_matches") func fileMatches(_ r: UInt64, _ p: UnsafePointer<UInt8>, _ n: UInt64, _ h: UInt64) -> Int32

/// DB-independent, non-expiring fence. Engine detach deliberately has no API.
/// The process registry and the OFD descriptor both survive plugin instances.
final class SessionOperationFence {
  enum Failure: Error { case invalid, unavailable(Int32) }
  private struct Held { let id: String; let root: UInt64; let file: UInt64 }
  private static let mutex = NSLock()
  private static var held: [String: Held] = [:]
  private static var failed: Set<String> = []
  private static let name = Array("community_auth_session.lock".utf8)

  static func validId(_ id: String) -> Bool {
    id.utf8.count == 36 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || $0 == 45 }
  }
  static func acquire(root: URL, id: String) throws -> Bool {
    // Android accepts this exact 36-character alphabet, not only UUID versions.
    guard validId(id) else { throw Failure.invalid }
    mutex.lock(); defer { mutex.unlock() }
    let path = root.resolvingSymlinksInPath().standardizedFileURL.path
    guard !failed.contains(path) else { throw Failure.unavailable(ESTALE) }
    if let h = held[path] {
      let check = name.withUnsafeBufferPointer { fileMatches(h.root, $0.baseAddress!, UInt64($0.count), h.file) }
      guard check == 0 else { failed.insert(path); throw Failure.unavailable(check) }
      return h.id == id
    }
    var r: UInt64 = 0
    let bytes = Array(path.utf8)
    var code = bytes.withUnsafeBufferPointer { rootOpen($0.baseAddress!, UInt64($0.count), &r) }
    guard code == 0 else { throw Failure.unavailable(code) }
    var f: UInt64 = 0
    code = name.withUnsafeBufferPointer { fileOpen(r, $0.baseAddress!, UInt64($0.count), 3, &f) }
    if code != 0 { _ = fileClose(r); throw Failure.unavailable(code) }
    code = rangeLock(f, 0, 2)
    if code != 0 {
      let a = fileClose(f), b = fileClose(r)
      guard a == 0 && b == 0 else { failed.insert(path); throw Failure.unavailable(a != 0 ? a : b) }
      if code == EAGAIN || code == EACCES { return false }
      throw Failure.unavailable(code)
    }
    held[path] = Held(id: id, root: r, file: f)
    return true
  }

  static func release(root: URL, id: String) throws {
    mutex.lock(); defer { mutex.unlock() }
    let path = root.resolvingSymlinksInPath().standardizedFileURL.path
    guard let h = held[path], h.id == id else { return }
    let check = name.withUnsafeBufferPointer { fileMatches(h.root, $0.baseAddress!, UInt64($0.count), h.file) }
    guard check == 0 else { failed.insert(path); throw Failure.unavailable(check) }
    let a = fileClose(h.file), b = fileClose(h.root)
    held.removeValue(forKey: path)
    guard a == 0 && b == 0 else { failed.insert(path); throw Failure.unavailable(a != 0 ? a : b) }
  }
}
