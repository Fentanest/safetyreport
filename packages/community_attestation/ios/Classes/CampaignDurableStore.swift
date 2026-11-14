import Foundation
import Darwin
@_silgen_name("sr_read") private func readFile(_ h: UInt64, _ p: UnsafeMutablePointer<UInt8>, _ n: UInt64, _ count: UnsafeMutablePointer<UInt64>) -> Int32
@_silgen_name("sr_write") private func writeFile(_ h: UInt64, _ p: UnsafePointer<UInt8>, _ n: UInt64) -> Int32
@_silgen_name("sr_sync") private func syncFile(_ h: UInt64) -> Int32
@_silgen_name("sr_rename") private func renameFile(_ r: UInt64, _ a: UnsafePointer<UInt8>, _ an: UInt64, _ b: UnsafePointer<UInt8>, _ bn: UInt64) -> Int32

/// Process-life owner + control-only snapshot. Every changed state flushes contents
/// and namespace through S1's checked FULLFSYNC/protection/no-follow core.
final class CampaignDurableStore {
  private var root: UInt64 = 0
  private var owner: UInt64 = 0
  private var current: UInt64 = 0
  private var failed = false
  private var committed: Data?
  private let ledgerName = "campaign_control_v1.json"
  private let ownerName = "campaign_owner.lock"
#if CCV2_TESTING
  /// Test-only durable fault injection, armed per child process. Each name
  /// models a persistent environment failure at an existing storage boundary:
  /// close_failure, owner_loss, rename_failure, file_fsync_failure,
  /// directory_fsync_failure, manifest_commit_crash (real mid-save exit).
  static var testCut: String? = nil
#endif
  private func bytes<T>(_ s: String, _ body: (UnsafePointer<UInt8>,UInt64) throws -> T) rethrows -> T {
    try Array(s.utf8).withUnsafeBufferPointer { try body($0.baseAddress!,UInt64($0.count)) }
  }
  private func checked(_ code: Int32) throws { if code != 0 { failed = true; throw CampaignFailure.code("Fault") } }
  init(url: URL) throws {
    try bytes(url.path) { try checked(rootOpen($0,$1,&root)) }
    try bytes(ownerName) { try checked(fileOpen(root,$0,$1,3,&owner)) }
    let lock = rangeLock(owner,0,2)
    guard lock == 0 else { _ = fileClose(owner); _ = fileClose(root); throw CampaignFailure.code("Unavailable") }
    // No deinit unlock: process-life owner cannot be reacquired in this process.
    // Sweep stage files left by interrupted saves. Safe: this init holds the
    // exclusive process owner lock, so no other live store can be mid-save in
    // this folder; a campaign-stage file can only be a dead process's leftover.
    // The ledger file itself is never touched here.
    if let names = try? FileManager.default.contentsOfDirectory(atPath:url.path) {
      for name in names where name.hasPrefix("campaign-stage-") && name.hasSuffix(".json") {
        try? FileManager.default.removeItem(at:url.appendingPathComponent(name))
      }
    }
  }
  func valid() -> Bool {
    if failed { return false }
#if CCV2_TESTING
    if Self.testCut == "owner_loss" { failed = true; return false }
#endif
    let ownerOk = bytes(ownerName) { fileMatches(root,$0,$1,owner) == 0 }
    let fileOk = current == 0 || bytes(ledgerName) { fileMatches(root,$0,$1,current) == 0 }
    if !ownerOk || !fileOk { failed = true }
    return !failed
  }
  func load() throws -> Row? {
    let code = bytes(ledgerName) { fileOpen(root,$0,$1,1,&current) }
    if code == ENOENT { return nil }
    try checked(code)
    var data = Data(), buffer = [UInt8](repeating:0,count:65536)
    while true {
      var count: UInt64 = 0
      try checked(buffer.withUnsafeMutableBufferPointer { readFile(current,$0.baseAddress!,UInt64($0.count),&count) })
      if count == 0 { break }
      data.append(contentsOf:buffer.prefix(Int(count)))
    }
    let row: Row
    do {
      guard let parsed = try JSONSerialization.jsonObject(with:data,options:.mutableContainers) as? Row else { try ccError("Fault") }
      row = parsed
    } catch let error as CampaignFailure { throw error }
    catch {
      // Preserve corrupt bytes at the authoritative path. Quarantine+fresh
      // initialization on the next launch would silently lose pending duties.
      failed = true; try ccError("Fault")
    }
    // Semantic/future-version errors are Fault, never a fresh ledger.
    try CampaignLedger.validateSaved(row); committed = data; return row
  }
  func save(_ row: Row) throws {
    guard valid() else { try ccError("Fault") }
    let data = try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys])
    // Still checked owner/inode above. Unchanged observations need no disk write.
    if committed == data { return }
    let stage = "campaign-stage-\(ccUUID()).json"
    var h: UInt64 = 0
    try bytes(stage) { try checked(fileOpen(root,$0,$1,2,&h)) }
    do {
      try data.withUnsafeBytes { p in try checked(writeFile(h,p.bindMemory(to:UInt8.self).baseAddress!,UInt64(data.count))) }
#if CCV2_TESTING
      if Self.testCut == "file_fsync_failure" { failed = true; _ = fileClose(h); throw CampaignFailure.code("Fault") }
#endif
      try checked(syncFile(h))
      // Keep the new descriptor pinned across replacement. Its path identity is
      // checked on the next call; no stale FD can authorize another snapshot.
#if CCV2_TESTING
      if Self.testCut == "rename_failure" { failed = true; _ = fileClose(h); throw CampaignFailure.code("Fault") }
#endif
      try bytes(stage) { a,an in try bytes(ledgerName) { b,bn in try checked(renameFile(root,a,an,b,bn)) } }
#if CCV2_TESTING
      // A real mid-save process death: renamed but never directory-synced.
      if Self.testCut == "manifest_commit_crash" { fflush(stdout); fflush(stderr); Darwin.exit(42) }
      if Self.testCut == "directory_fsync_failure" { failed = true; throw CampaignFailure.code("Fault") }
#endif
      try checked(syncFile(root))
#if CCV2_TESTING
      if Self.testCut == "close_failure" { failed = true; throw CampaignFailure.code("Fault") }
#endif
      if current != 0 { try checked(fileClose(current)) }; current = h; committed = data
    } catch { _ = fileClose(h); failed = true; throw error }
  }
}
