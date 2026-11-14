import Foundation

/// Native memory identity belongs to one plugin engine, before any store opens.
/// The serial fence covers admission, native effects and irreversible deletion.
final class CampaignControlV2Session {
  let sessionId = ccUUID(), engineId = ccUUID()
  let serial = NSRecursiveLock()
  // Counter guard only: taken briefly and never waited on while held. The
  // ledger's terminal recheck (tryInternalRelease, called under the ledger
  // mutex from collect paths including closeActualRoot's final fence) DOES
  // run while this lock is held by the same thread: closeActualRoot takes
  // the session serial, withFinalBarrier takes bookkeeping, then the body
  // re-enters bookkeeping read-only via barrierReleaseReady. It is an
  // NSRecursiveLock for exactly that same-thread nesting; cross-thread
  // exclusion is unchanged, no path waits on another thread while holding
  // it, and withFinalBarrier bodies do bounded work only.
  private let bookkeeping = NSRecursiveLock()
  private var queued = 0, active = 0
  private var leases = Set<String>()
  private var stopped = false
  private(set) var everAttached = false
  private weak var root: CampaignControlV2Attachment?
  private var binding: Row?
  private var candidate: String?
  private var cached: Row?
  var description: Row { ["sessionId":sessionId,"engineId":engineId,"kind":"engine","runId":NSNull()] }

  func requireAdmission() throws {
    bookkeeping.lock(); defer { bookkeeping.unlock() }
    guard !stopped, candidate == nil else { try ccError("Foreign") }
  }
  func bind(_ a: CampaignControlV2Attachment, ledgerEpoch: String, processEpoch: String) throws {
    guard !everAttached, !stopped else { try ccError("Foreign") }
    everAttached = true; root = a
    binding = ["ledgerEpoch":ledgerEpoch,"processEpoch":processEpoch,"rootId":a.id,"generation":a.generation,"producerCapability":a.dartCapability]
  }
  // Accepted work is registered before DispatchQueue.async. No enrollment may
  // slip between the final zero check and deletion: the lock stays held there.
  func enqueue(completion: Bool = false) throws {
    bookkeeping.lock(); defer { bookkeeping.unlock() }
    guard !stopped || completion else { try ccError("Foreign") }; queued += 1
  }
  func perform<T>(queuedCall: Bool = false, _ body: () throws -> T) rethrows -> T {
    serial.lock(); defer { serial.unlock() }
    bookkeeping.lock(); if queuedCall { queued -= 1 }; active += 1; bookkeeping.unlock()
    defer { bookkeeping.lock(); active -= 1; bookkeeping.unlock() }
    return try body()
  }
  func acquired(_ id: String) { bookkeeping.lock(); leases.insert(id); bookkeeping.unlock() }
  func released(_ id: String) { bookkeeping.lock(); leases.remove(id); bookkeeping.unlock() }
  // Native barrier recheck reads this under the session leaf lock only; it
  // never acquires ledger state, so ledger->session nesting cannot invert.
  func barrierReleaseReady() -> Bool {
    bookkeeping.lock(); defer { bookkeeping.unlock() }
    return queued == 0 && active <= 1 && leases.isEmpty
  }
  func withFinalBarrier(_ body: () throws -> Bool) throws -> Bool {
    bookkeeping.lock(); defer { bookkeeping.unlock() }
    guard candidate != nil, queued == 0, active <= 1, leases.isEmpty, !stopped else { return false }
    let closed = try body()
    if closed { stopped = true }
    return closed
  }
  func detach() throws {
    serial.lock(); defer { serial.unlock() }
    bookkeeping.lock(); stopped = true; bookkeeping.unlock()
    if let a = root { try a.owner?.detached(a) }
  }
  func finish(_ args: Row) throws -> Row {
    serial.lock(); defer { serial.unlock() }
    do {
      try CampaignLedger.validate("finishOwnedScope",args)
      guard args.s("sessionId") == sessionId else { try ccError("CompletionMismatch") }
      let digest = try ccCanonical(args)
      if let candidate = candidate, !ccExact(candidate,digest) { try ccError("CompletionMismatch") }
      if let cached = cached { return try ccCopy(cached) }
      guard let binding = binding, let a = root, let ledger = a.owner else { try ccError("CompletionUnavailable") }
      for key in ["ledgerEpoch","processEpoch","rootId","producerCapability"] {
        guard ccExact(args.s(key),binding.s(key)) else { try ccError("CompletionMismatch") }
      }
      guard args.n("generation") == binding.n("generation") else { try ccError("CompletionMismatch") }
      candidate = digest
      try ledger.closeAdmission(a)
      guard try ledger.closeActualRoot(a) else { try ccError("CompletionPending") }
      let reply: Row = ["disposition":"OwnedScopeClosed","grant":false,"sessionId":sessionId,"completionId":args.s("completionId")]
      cached = reply; return try ccCopy(reply)
    } catch {
      let code = ccErrorEnvelope(error).s("code")
      throw CampaignFailure.lifecycle(code)
    }
  }
}

/// Production routing is also the native host port used by Dart integration.
/// A completion notice is routed before the lazy provider; payload IDs never
/// select a ledger or an attachment. Closed sessions cannot resurrect a root.
final class CampaignControlV2EngineChannel {
  let session: CampaignControlV2Session
  private let provider: () throws -> CampaignLedger
  private var attachment: CampaignControlV2Attachment?
  init(session: CampaignControlV2Session = CampaignControlV2Session(), provider: @escaping () throws -> CampaignLedger) {
    self.session = session; self.provider = provider
  }
  static func validate(_ method: String, _ input: Row) throws {
    do { try CampaignLedger.validate(method,input) }
    catch {
      if method == "finishOwnedScope" { throw CampaignFailure.lifecycle(ccErrorEnvelope(error).s("code")) }
      throw error
    }
  }
  /// Methods the native side implements: the 24 retained business methods,
  /// the transport framing and the three observations plus finishOwnedScope.
  /// Anything else the schema knows (e.g. recoverControl) is rejected here,
  /// BEFORE any lazy store/root side effect — the same posture as removed
  /// entries. iOS defers automatic recovery (D227): no new wire is executed.
  private static let implemented: Set<String> = {
    var s = Set((CampaignControlV2Codec.schema["x-businessMethods"] as? [String:Any] ?? [:]).keys)
    if let defs = CampaignControlV2Codec.schema["$defs"] as? [String:Any],
       let rpc = defs["rpc"] as? [String:Any],
       let oneOf = rpc["oneOf"] as? [[String:Any]] {
      for m in oneOf {
        if let method = (m["properties"] as? [String:Any])?["method"] as? [String:Any],
           let c = method["const"] as? String { s.insert(c) }
      }
    }
    return s
  }()
  func call(_ method: String, _ input: Row, queuedCall: Bool = false) throws -> Row {
    try session.perform(queuedCall:queuedCall) {
      try Self.validate(method,input)
      guard Self.implemented.contains(method) else { try ccError("Unsupported") }
      if method == "finishOwnedScope" { return try session.finish(input) }
      if let a = attachment { return try a.owner!.call(method,input,attachment:a) }
      guard !session.everAttached else { try ccError("Foreign") }
      try session.requireAdmission()
      let ledger = try provider(), a = try ledger.attach(session:session)
      attachment = a
      return try ledger.call(method,input,attachment:a)
    }
  }
}
