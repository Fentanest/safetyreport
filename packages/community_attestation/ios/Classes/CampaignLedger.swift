import Foundation
import Darwin
import CryptoKit
import CoreFoundation

// Android elapsedRealtime includes sleep. systemUptime/absolute_time do not
// provide that contract; the SDK's continuous clock explicitly advances asleep.
func ccElapsedMilliseconds() -> Int64 {
  var info = mach_timebase_info_data_t()
  guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom != 0 else { return -1 }
  let ms = Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1_000_000
  guard ms.isFinite, ms >= 0, ms < Double(Int64.max) else { return -1 }
  return Int64(ms)
}

// Native control state only. No credential, community DB or scheduler access.
typealias Row = NSMutableDictionary
enum CampaignFailure: Error { case code(String); case lifecycle(String) }
func ccErrorEnvelope(_ error: Error) -> Row {
  let code: String
  let lifecycle: Bool
  switch error {
  case CampaignFailure.code(let value): code = value; lifecycle = false
  case CampaignFailure.lifecycle(let value): code = value; lifecycle = true
  default: code = "Fault"; lifecycle = false
  }
  // Fault includes ambiguous persistence/owner loss. A caller must resolve it;
  // false is reserved for confirmed rejection/rollback.
  return ["code":code,"accepted":(lifecycle || code == "Fault") ? NSNull() : NSNumber(value:false),"retryable":["StorageWait","CapacityWait","Unavailable","CompletionPending"].contains(code)]
}
func ccError(_ code: String) throws -> Never { throw CampaignFailure.code(code) }
func ccExact(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
func ccCopy(_ row: Row) throws -> Row {
  try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject:row), options:.mutableContainers) as! Row
}
func ccUUID() -> String { UUID().uuidString.lowercased() }
func ccHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
  let digits = Array("0123456789abcdef".utf8)
  var output: [UInt8] = []
  for byte in bytes { output.append(digits[Int(byte >> 4)]); output.append(digits[Int(byte & 15)]) }
  return String(decoding:output,as:UTF8.self)
}
func ccDigest(_ s: String) -> String { ccHex(SHA256.hash(data:Data(s.utf8))) }
func ccCanonical(_ v: Any) throws -> String { try CampaignControlV2Codec.canonical(v) }
extension NSMutableDictionary {
  func s(_ k: String) -> String { self[k] as? String ?? "" }
  func n(_ k: String) -> Int64 { (self[k] as? NSNumber)?.int64Value ?? 0 }
  func b(_ k: String) -> Bool { (self[k] as? NSNumber)?.boolValue ?? false }
  func row(_ k: String) -> Row? { self[k] as? Row }
}

final class CampaignLedger {
  static func validate(_ method: String, _ a: Row) throws { try CampaignControlV2Codec.validateRPC(method,a) }
  private let mutex = NSRecursiveLock()
  private var attachments: [String: CampaignControlV2Attachment] = [:]
  private var signingKey = SymmetricKey(size: .bits256)
  private var executingConsumer = ""
  private var executingProducer = ""
  private let admissionStarts: Set<String> = ["beginBootstrap","enterOrCoalesceDriver","reserveUnit","enterUnit","beginWrite","enterWrite","beginProtected","enterProtected","acquireStop"]
  private var state: Row
  private let persist: (Row) throws -> Void
  private let ownerValid: () -> Bool
  private let elapsed: () -> Int64
  let processEpoch: String
  private var fault = false
  private var c: Row { state.row("control")! }
  init(saved: Row?, processEpoch: String = ccUUID(), elapsed: @escaping () -> Int64, ownerValid: @escaping () -> Bool, persist: @escaping (Row) throws -> Void) throws {
    self.processEpoch = processEpoch; self.elapsed = elapsed; self.ownerValid = ownerValid; self.persist = persist
    guard elapsed() >= 0 else { throw CampaignFailure.code("Unavailable") }
    state = saved ?? ["control": Row(dictionary:["schemaVersion":2,"ledgerEpoch":ccUUID(),"barrierGeneration":Int64(0),"resetState":"Ready"])]
    try Self.validateSaved(state)
    c["schemaVersion"] = 2
    c["processEpoch"] = processEpoch; c["health"] = "Recovering"
    c.removeObjects(forKeys:["bootstrap","bootstrapVerified","activeDriver","planner","nextSeq","currentIntent","evaluationReqSeq","evaluationScheduledThrough","evaluationDoneSeq","evaluationDueMs","controlRetryCount","lastRecovery"])
    // This is exclusively the control snapshot. No personal DB/session/outbox
    // participates. Removed feature state is retired, never applied as success.
    for table in ["intent","delivery","unit_retry","evaluation_event","pending_outcome","operation_receipt"] { state.removeObject(forKey:table) }
    for table in ["participant","permit","barrier","request_root","request_lane","request_ticket","request_head","request_receipt"] { state[table] = Row() }
    try persist(state)
  }

  private func deadline(after delay: Int64) throws -> Int64 {
    let now = elapsed()
    guard now >= 0, delay >= 0, now <= Int64.max-delay else { try ccError("Fault") }
    return now+delay
  }
  private func bump(_ k: String) throws { guard c.n(k) < Int64.max else { try ccError("Fault") }; c[k] = c.n(k)+1 }
  private func all(_ table: String) -> [Row] { (state.row(table)?.allValues ?? []).compactMap { $0 as? Row } }
  private func get(_ table: String, _ id: String) -> Row? { state.row(table)?.row(id) }
  // Native storage classification only, never a public payload or caller
  // proof. Rows written before origin existed read back as unknown and are
  // never promoted. OwnerId text alone never classifies internal.
  private func barrierOrigin(_ row: Row) -> String {
    let o = row.s("origin")
    return o.isEmpty ? "unknown" : o
  }
  private func put(_ table: String, _ id: String, _ row: Row) throws {
    let budget = ["request_root","request_ticket"].contains(table) ? 4096 :
      (["participant","permit","barrier"].contains(table) && get(table,id) == nil ? 12288 : 16384)
    guard try ccCanonical(row).utf8.count <= budget else { try ccError("CapacityWait") }
    if state.row(table) == nil { state[table] = Row() }
    if get(table,id) == nil && (state.row(table)?.count ?? 0) >= 20000 { collectResources() }
    guard get(table,id) != nil || (state.row(table)?.count ?? 0) < 20000 else { try ccError("CapacityWait") }
    state.row(table)![id] = row
  }
  private func result(_ code: String, _ grant: Bool = false, _ values: [String: Any] = [:]) -> Row { let r = Row(dictionary: values); r["code"] = code; r["grant"] = grant; return r }
  private func own(_ table: String, _ id: String, _ engine: String, parentAccess: Bool = false) throws -> Row {
    guard let r = get(table,id), r.s("rootId") == engine, r.s("processEpoch") == processEpoch else { try ccError("Foreign") }
    if !parentAccess && (r.s("consumerOwner") != executingConsumer || r.s("producer") != executingProducer) { try ccError("IntentOwnerMismatch") }
    return r
  }
  private func permits(_ handle: String? = nil, protection: Bool? = nil) -> [Row] {
    all("permit").filter { $0.s("state") != "Closed" && (handle == nil || $0.s("holderHandle") == handle) && (protection == nil || ($0.s("kind") != "business_write") == protection) }
  }
  private func children(_ id: String) -> [Row] { all("participant").filter { $0.s("parentHandle") == id && ($0.s("state") != "Ended" || !$0.b("actualEndConfirmed")) } }
  private func barrier() throws -> Row? { let live = all("barrier").filter { $0.s("state") != "Released" }; guard live.count <= 1 else { try ccError("Fault") }; return live.first }
  private func stopped() throws -> Bool { try barrier() != nil }
  private func expire() throws {
    if let b = try barrier(), b.s("state") == "Held", elapsed() >= b.n("deadlineElapsedMs") {
      b["state"] = "Stale"
      for p in all("permit") where p.s("barrierId") == b.s("id") && p.s("state") == "Granted" { p["state"] = "Closed" }
    }
  }
  private func ready(_ allowReset: Bool = false) throws {
    guard c.s("health") == "Ready", allowReset || c.s("resetState") == "Ready" else { try ccError("StorageWait") }
  }
  private func bound(_ a: Row) throws { guard a.s("dbUuid") == c.s("boundDbUuid") else { try ccError("Stale") } }
  private func barrierOwned(_ a: Row, _ e: String, held: Bool = true, parentAccess: Bool = false) throws -> Row {
    let b = try own("barrier",a.s("barrierId"),e,parentAccess:parentAccess)
    guard ccExact(b.s("ownerId"),a.s("ownerId")), b.n("generation") == a.n("generation") else { try ccError("Foreign") }
    guard !held || b.s("state") == "Held" else { try ccError("InvalidTransition") }; return b
  }
  private func clearSlots(_ id: String) {
    for k in ["activeDriver"] where c.s(k) == id { c.removeObject(forKey:k) }
  }
  private func revoke(_ p: Row) throws {
    if p.s("state") == "Ended" { return }
    let id = p.s("id"); p["revokeRequested"] = true
    for r in permits(id) where r.s("state") == "Granted" { r["state"] = "Closed" }
    if p.s("state") == "Reserved" { p["state"] = "Ended"; p["endReason"] = "never_entered" }
    else if p.s("state") == "Running" && p.b("covered") { p["state"] = permits(id).isEmpty ? "Fenced" : "Revoking" }
    if ["Ended", "Fenced"].contains(p.s("state")) { clearSlots(id) }
    for ch in children(id) { try revoke(ch) }
  }
  private func close(_ p: Row, actual: Bool = false) throws {
    p["state"] = "Closed"
    if actual { p["actualEndConfirmed"] = true }
    if let holder = get("participant",p.s("holderHandle")), holder.s("state") == "Revoking", permits(holder.s("id")).isEmpty {
      holder["state"] = "Fenced"; clearSlots(holder.s("id"))
    }
  }

  private func drained() -> String {
    if !permits(protection:false).isEmpty { return "Timeout" }
    let ps = all("participant").filter { $0.s("state") != "Ended" || !$0.b("actualEndConfirmed") }
    return ps.isEmpty ? "Drained" : ps.allSatisfy { $0.s("state") == "Fenced" } ? "DrainedFenced" : "Timeout"
  }
  private func reserve(_ e: String, _ db: String, _ unit: String, _ parent: String?, _ covered: Bool) throws -> Row {
    let p: Row = ["id":ccUUID(), "rootId":e, "processEpoch":processEpoch, "dbUuid":db, "unit":unit, "parentHandle":parent as Any? ?? NSNull(), "covered":covered, "state":"Reserved", "consumerOwner":executingConsumer, "producer":executingProducer, "actualEndConfirmed":false]
    try put("participant",p.s("id"),p); return p
  }
  private func ancestorsAdmit(_ participant: Row) -> Bool {
    var current = participant, seen = Set<String>()
    while let parentId = current["parentHandle"] as? String {
      guard seen.insert(parentId).inserted, let parent = get("participant",parentId),
        parent.s("state") == "Running", parent.s("rootId") == participant.s("rootId"),
        parent.s("dbUuid") == participant.s("dbUuid") else { return false }
      current = parent
    }
    return true
  }
  private func canEnd(_ p: Row) -> Bool {
    !all("permit").contains { $0.s("holderHandle") == p.s("id") && ($0.s("state") != "Closed" || !$0.b("actualEndConfirmed")) } && children(p.s("id")).isEmpty
  }
  private func end(_ p: Row, _ reason: String) {
    p["state"] = "Ended"; p["endReason"] = reason; p["actualEndConfirmed"] = true; clearSlots(p.s("id"))
  }
  static func validateSaved(_ state: Row) throws {
    guard let c = state.row("control"), [1,2].contains(c.n("schemaVersion")),
      UUID(uuidString:c.s("ledgerEpoch")) != nil,
      ["Ready","InProgress"].contains(c.s("resetState")), c.n("barrierGeneration") >= 0 else { try ccError("Fault") }
    for k in ["schemaVersion","barrierGeneration"] {
      guard let n = c[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !["f","d"].contains(String(cString:n.objCType)), n.int64Value >= 0 else { try ccError("Fault") }
    }
    func integer(_ row: Row, _ key: String) -> Int64? {
      guard let n = row[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !["f","d"].contains(String(cString:n.objCType)) else { return nil }
      return n.int64Value
    }
    let states: [String:Set<String>] = ["participant":["Reserved","Running","Revoking","Fenced","Ended"], "permit":["Granted","InUse","Closed"], "barrier":["Held","Stale","Released"], "intent":["Current","Consumed","Obsolete"], "delivery":["Pending","Applying","Applied","Claimed","Finished","Retired"]]
    for table in ["participant","permit","barrier","operation_receipt","request_root","request_lane","request_ticket","request_head","request_receipt","intent","delivery","unit_retry","evaluation_event","pending_outcome"] {
      guard state[table] == nil || state.row(table) != nil else { try ccError("Fault") }
      guard (state.row(table)?.count ?? 0) <= 20000 else { try ccError("Fault") }
      for value in state.row(table)?.allValues ?? [] {
        guard try ccCanonical(value).utf8.count <= 16384 else { try ccError("Fault") }
        guard let r = value as? Row else { try ccError("Fault") }
        if let allowed = states[table], !allowed.contains(r.s("state")) { try ccError("Fault") }
        if table == "permit" && !["business_write","community_prepare","personal_destructive","db_reset"].contains(r.s("kind")) { try ccError("Fault") }
        if table == "barrier" {
          let o = r.s("origin")
          if !o.isEmpty && !["native_db_reset","ordinary_owner","unknown"].contains(o) { try ccError("Fault") }
        }
        if table == "intent" {
          guard ["Ready","At","None"].contains(r.s("semantic")) else { try ccError("Fault") }
          if r.s("semantic") != "None" { guard let due = integer(r,"absDueMs"), due >= 0 else { try ccError("Fault") } }
        }
        if table == "participant" { guard let n = r["covered"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { try ccError("Fault") } }
        if table == "unit_retry" {
          guard let n = integer(r,"noProgressCount"), (0...6).contains(n) else { try ccError("Fault") }
          if r["retryAtMs"] != nil && !(r["retryAtMs"] is NSNull) {
            guard let at = integer(r,"retryAtMs"), at >= 0 else { try ccError("Fault") }
          } else if n > 0 { try ccError("Fault") }
        }
      }
    }
  }
  private func transaction<T>(_ body: () throws -> T) throws -> T {
    mutex.lock(); defer { mutex.unlock() }
    guard !fault, ownerValid(), elapsed() >= 0 else { fault = true; try ccError("Fault") }
    let backup = try ccCopy(state)
    do {
      let value = try body()
      // A persistence error can be an ambiguous commit. Fail closed; do not
      // report accepted=false or permit another issuance in this process.
      do {
        try persist(state)
#if CCV2_TESTING
        if faultAfterDurableCommit { faultAfterDurableCommit = false; throw CampaignFailure.code("Fault") }
#endif
      } catch { fault = true; throw CampaignFailure.code("Fault") }
      return value
    } catch { state = backup; throw error }
  }
  private func slot(_ root: String, _ lane: String) -> String { root + ":" + lane }
  private func laneState(_ root: String, _ lane: String) throws -> Row {
    guard let cursor = get("request_lane",slot(root,lane)) else { try ccError("Foreign") }
    let n = cursor.n("acceptedThrough"), head = get("request_head",slot(root,lane))?.s("state") ?? "empty"
    return ["acceptedThrough":n,"nextSeq":n == Int64.max ? NSNull() : NSNumber(value:n+1),"headState":head,"sequenceExhausted":n == Int64.max]
  }
  private func current(_ attachment: CampaignControlV2Attachment) throws {
    guard attachment.owner === self, attachments[attachment.id] === attachment, !attachment.closed,
      get("request_root",attachment.id) != nil else { try ccError("Foreign") }
  }
  func attach(session: CampaignControlV2Session = CampaignControlV2Session()) throws -> CampaignControlV2Attachment {
    session.serial.lock(); defer { session.serial.unlock() }
    try session.requireAdmission()
    guard !session.everAttached else { try ccError("Foreign") }
    let a = CampaignControlV2Attachment(session:session)
    try installAttachment(a)
    return a
  }
  private func installAttachment(_ a: CampaignControlV2Attachment) throws {
    mutex.lock(); defer { mutex.unlock() }
    try transaction {
      // Each actual engine reserves two lanes against the common budget.
      guard get("request_root",a.id) == nil else { try ccError("Foreign") }
      guard (state.row("request_root")?.count ?? 0) < 10000 else { try ccError("CapacityWait") }
      try put("request_root",a.id,["id":a.id,"generation":a.generation])
      for lane in ["work","settle"] {
        let id = slot(a.id,lane)
        try put("request_lane",id,["id":id,"acceptedThrough":Int64(0)])
        state.row("request_head")?.removeObject(forKey:id)

      }
      for producer in ["dartRoot","nativeDispatcher"] {
        try put("request_ticket",slot(a.id,producer),["id":slot(a.id,producer),"work":Row(dictionary:["ordinal":Int64(0)]),"settle":Row(dictionary:["ordinal":Int64(0)])])
      }
    }
    try a.bind(to:self); try a.session.bind(a,ledgerEpoch:c.s("ledgerEpoch"),processEpoch:processEpoch); attachments[a.id] = a
  }
  private func assignedHandle(_ issuer: Row) throws -> Row? {
    guard let seq = issuer["assignedSeq"], let ticket = issuer.row("ticket") else { return nil }
    let h = try ccCopy(ticket); h["seq"] = seq; h["digest"] = issuer.s("digest")
    h["requestId"] = "r2:\(ticket.s("rootId")):\(ticket.s("lane") == "work" ? "w" : "s"):\(issuer.n("assignedSeq"))"
    return h
  }
  private func ticketSlot(_ t: Row) throws -> Row {
    guard let r = get("request_ticket",slot(t.s("rootId"),t.s("producer")))?.row(t.s("lane")) else { try ccError("Foreign") }; return r
  }
  private func checkOwner(_ t: Row, _ a: CampaignControlV2Attachment, native: Bool) throws {
    try current(a)
    guard t.s("ledgerEpoch") == c.s("ledgerEpoch"), t.s("processEpoch") == processEpoch else { try ccError("Stale") }
    guard t.s("rootId") == a.id, t.s("producer") == (native ? "nativeDispatcher" : "dartRoot"),
      ccExact(t.s("producerCapability"),a.capability(t.s("producer"))) else { try ccError("IntentOwnerMismatch") }
  }
  private func checkTicket(_ t: Row, _ a: CampaignControlV2Attachment, native: Bool) throws {
    try checkOwner(t,a,native:native)
    guard try CampaignControlV2Codec.authentic(t,key:signingKey) else { try ccError("IntentOwnerMismatch") }
    let issuer = try ticketSlot(t)
    guard t.n("intentOrdinal") <= issuer.n("ordinal") else { try ccError("UnknownDisposition") }
    if t.n("intentOrdinal") == issuer.n("ordinal"), let issued = issuer.row("ticket") {
      guard CampaignControlV2Codec.equal(CampaignControlV2Codec.core(t),CampaignControlV2Codec.core(issued)) else { try ccError("IntentOwnerMismatch") }
    }
  }
  private func transport(_ disposition: String, _ values: [String: Any] = [:]) -> Row {
    let r = Row(dictionary:values); r["disposition"] = disposition; r["grant"] = false; return r
  }
  private func capacityWait() -> Bool {
    if (state.row("request_root")?.count ?? 0) >= 10000 { return true }
    return ["participant","permit","barrier"].contains { (state.row($0)?.count ?? 0) >= 20000 }
  }
  private func statusV2(_ a: CampaignControlV2Attachment) throws -> Row {
    let ordinals = Row()
    for lane in ["work","settle"] {
      let n = get("request_ticket",slot(a.id,"dartRoot"))!.row(lane)!.n("ordinal")
      guard n < Int64.max else { try ccError("SequenceExhausted") }; ordinals[lane] = n+1
    }
    return result(c.s("health"),false,["health":c.s("health"),"ledgerEpoch":c.s("ledgerEpoch"),"processEpoch":processEpoch,"engineId":a.session.engineId,"completionSession":a.session.description,"rootId":a.id,"generation":a.generation,"boundDbUuid":c["boundDbUuid"] ?? NSNull(),"resetState":c.s("resetState"),"capacityWait":capacityWait(),"producerCapability":a.dartCapability,"nextIntentOrdinal":ordinals,"lanes":["work":try laneState(a.id,"work"),"settle":try laneState(a.id,"settle")]])
  }

  func call(_ method: String, _ input: Row, attachment a: CampaignControlV2Attachment, native: Bool = false) throws -> Row {
    a.session.serial.lock(); defer { a.session.serial.unlock() }
    if method == "finishOwnedScope" { return try a.session.finish(input) }
    try Self.validate(method,input)
    let args = try ccCopy(input)
    mutex.lock(); defer { mutex.unlock() }
    guard !fault, ownerValid(), elapsed() >= 0 else { fault = true; try ccError("Fault") }
    try current(a)
    if ["status","processIncarnation"].contains(method) { return try ccCopy(statusV2(a)) }
    if method == "laneSnapshot" {
      guard args.s("rootId") == a.id, args.s("ledgerEpoch") == c.s("ledgerEpoch"), args.s("processEpoch") == processEpoch else { try ccError("Stale") }
      return ["protocol":2,"ledgerEpoch":c.s("ledgerEpoch"),"processEpoch":processEpoch,"rootId":a.id,"code":c.s("health"),"grant":false,"lane":args.s("lane"),"state":try laneState(a.id,args.s("lane"))]
    }
    return try transaction {
      try current(a); try expire()
      if method == "issueIntentTicket" {
        try checkOwner(args,a,native:native)
        let issuer = try ticketSlot(args), n = issuer.n("ordinal")
        if args.n("intentOrdinal") == n, let prior = issuer.row("ticket") {
          guard CampaignControlV2Codec.equal(CampaignControlV2Codec.core(prior),CampaignControlV2Codec.core(args)) else { try ccError("IntentOwnerMismatch") }
          return transport("IssuedMine",["ticket":try ccCopy(prior)])
        }
        guard n < Int64.max else { try ccError("SequenceExhausted") }
        guard args.n("intentOrdinal") == n+1 else { try ccError(args.n("intentOrdinal") <= n ? "Retired" : "Gap") }
        guard issuer.row("ticket") == nil || issuer.s("state") == "retired" else { try ccError("UnknownDisposition") }
        let t = try ccCopy(args); t["intentTicket"] = try CampaignControlV2Codec.sign(CampaignControlV2Codec.core(t),key:signingKey)
        issuer["ordinal"] = n+1; issuer["ticket"] = t; issuer["state"] = "unassigned"; issuer.removeObjects(forKeys:["assignedSeq","digest"])
        try put("request_ticket",slot(a.id,t.s("producer")),get("request_ticket",slot(a.id,t.s("producer")))!)
        return transport("IssuedMine",["ticket":try ccCopy(t)])
      }
      let t = args.row("ticket") ?? args.row("handle")!
      try checkTicket(t,a,native:native)
      let issuer = try ticketSlot(t), id = slot(a.id,t.s("lane")), h = get("request_head",id) ?? Row(dictionary:["id":id,"state":"empty"]), cursor = get("request_lane",id)!, receipt = get("request_receipt",id)
      if method == "resolveRequest" || method == "stageRequest" {
        if t.n("intentOrdinal") < issuer.n("ordinal") || issuer.s("state") == "retired" { return transport("RetiredMine") }
        if let assigned = try assignedHandle(issuer) {
          if method == "stageRequest", args.n("expectedNext") != assigned.n("seq") { try ccError("Gap") }
          if method == "stageRequest", let command = args.row("command") {
            let digest = try ccDigest(ccCanonical(["ticketCore":CampaignControlV2Codec.core(t),"seq":assigned.n("seq"),"command":command]))
            guard ccExact(digest,assigned.s("digest")) else { try ccError("IntentPayloadChanged") }
          }
          return transport(h.s("state") == "prepared" ? "PreparedMine" : "AcceptedMine",["handle":try ccCopy(assigned)])
        }
        if method == "resolveRequest" {
          return transport("NotPreparedThisIntent",["ticket":try ccCopy(t),"intentState":"unassigned","laneState":try laneState(a.id,t.s("lane"))])
        }
        if h.s("state") != "empty" { return transport("HeadOwnedByOtherIntent") }
        guard cursor.n("acceptedThrough") < Int64.max else { try ccError("SequenceExhausted") }
        if args.n("expectedNext") < cursor.n("acceptedThrough")+1 {
          return transport("NotPreparedThisIntent",["ticket":try ccCopy(t),"intentState":"unassigned","laneState":try laneState(a.id,t.s("lane"))])
        }
        guard args.n("expectedNext") == cursor.n("acceptedThrough")+1 else { try ccError("Gap") }
        let command = args.row("command")!, m = command.s("businessMethod")
        let methods = CampaignControlV2Codec.businessMethods
        guard methods[m]?["lane"] as? String == t.s("lane") else { try ccError("Invalid") }
        guard !a.admissionClosed || !admissionStarts.contains(m) else { try ccError("Foreign") }
        guard try ccCanonical(command.row("payload")!).utf8.count <= 8192 else { try ccError("CapacityWait") }
        let handle = try ccCopy(t); handle["seq"] = args.n("expectedNext")
        handle["requestId"] = "r2:\(a.id):\(t.s("lane") == "work" ? "w" : "s"):\(args.n("expectedNext"))"
        handle["digest"] = try ccDigest(ccCanonical(["ticketCore":CampaignControlV2Codec.core(t),"seq":handle.n("seq"),"command":command]))
        issuer["assignedSeq"] = handle.n("seq"); issuer["digest"] = handle.s("digest"); issuer["state"] = "prepared"
        let row: Row = ["id":id,"state":"prepared","handle":handle,"command":try ccCopy(command)]
        try put("request_ticket",slot(a.id,t.s("producer")),get("request_ticket",slot(a.id,t.s("producer")))!)
        try put("request_head",id,row)
        return transport("PreparedMine",["handle":try ccCopy(handle)])
      }
      guard let assigned = try assignedHandle(issuer), CampaignControlV2Codec.equal(assigned,t) else {
        if t.n("seq") <= cursor.n("acceptedThrough") { try ccError("Retired") }
        try ccError("IntentOwnerMismatch")
      }
      if method == "ackRequest", issuer.s("state") == "retired" { return transport("AlreadyAcked") }
      guard h.row("handle").map({ CampaignControlV2Codec.equal($0,t) }) == true else { try ccError("Retired") }
      if method == "executeRequest" {
        if h.b("cancelled") { return transport("Cancelled",["accepted":true]) }
        if h.s("state") == "accepted" || h.s("state") == "pinned" {
          let reply = try ccCopy(receipt!.row("reply")!), r = reply.row("result")!
          r["grant"] = false; r["replayed"] = true
          return transport("AcceptedMine",["accepted":true,"handle":try ccCopy(t),"reply":reply])
        }
        guard h.s("state") == "prepared" else { try ccError("InvalidTransition") }
        let command = h.row("command")!, payload = try ccCopy(command.row("payload")!)
        guard !a.admissionClosed || !admissionStarts.contains(command.s("businessMethod")) else { try ccError("Foreign") }
        payload["requestId"] = t.s("requestId"); executingConsumer = t.s("consumerOwner"); executingProducer = t.s("producer")
        defer { executingConsumer = ""; executingProducer = "" }
        let r = try execute(command.s("businessMethod"),payload,a.id); r["replayed"] = false
#if CCV2_TESTING
        if rollbackBeforeReceipt { rollbackBeforeReceipt = false; try ccError("StorageWait") }
#endif
        // Exact output validation is inside the same rollback boundary.
        try CampaignControlV2Codec.validate(r,definition:"result_"+command.s("businessMethod"))
        guard try ccCanonical(r).utf8.count <= 8192 else { try ccError("CapacityWait") }
        let reply: Row = ["businessMethod":command.s("businessMethod"),"result":r]
        try put("request_receipt",id,["id":id,"state":"accepted","reply":reply])
        cursor["acceptedThrough"] = t.n("seq"); h["state"] = "accepted"; issuer["state"] = "accepted"
        return transport("AcceptedMine",["accepted":true,"handle":try ccCopy(t),"reply":try ccCopy(reply)])
      }
      if method == "cancelUnaccepted" {
        if h.s("state") == "accepted", let reply = receipt?.row("reply") {
          let replay = try ccCopy(reply); replay.row("result")?["grant"] = false; replay.row("result")?["replayed"] = true
          return transport("AcceptedMine",["accepted":true,"handle":try ccCopy(t),"reply":replay])
        }
        if h.b("cancelled") { return transport("Cancelled",["accepted":true]) }
        guard h.s("state") == "prepared" else { try ccError("InvalidTransition") }
        cursor["acceptedThrough"] = t.n("seq"); issuer["state"] = "accepted"
        h["state"] = "accepted"; h["cancelled"] = true
        try put("request_receipt",id,["id":id,"state":"accepted","cancelled":true])
        return transport("Cancelled",["accepted":true])
      }
      if method == "consumeRequest" {
        guard h.s("state") == "accepted" || h.s("state") == "pinned" else { try ccError("InvalidTransition") }
        // The original messenger/consumer accepts the grant and its obligations
        // synchronously; ACK never substitutes for business completion.
        h["consumption"] = args.s("consumption")
        return transport("Consumed")
      }
      if method == "ackRequest" {
        guard h["consumption"] != nil else { try ccError("InvalidTransition") }
        issuer["state"] = "retired"
        state.row("request_head")?.removeObject(forKey:id)
        state.row("request_receipt")?.removeObject(forKey:id)
        collectResources()
        return transport("Acked")
      }
      try ccError("Unsupported")
    }
  }
  /// The only source of actual-end confirmation is an existing authenticated
  /// owned end/actualTxnEnd/closeProtected/releaseStop/bootstrapActualEnd call.
  /// Its private original gateway joins actual work/manager cleanup before that
  /// call. Native does not inspect Dart futures or trust engine destruction.
  func closeAdmission(_ a: CampaignControlV2Attachment) throws {
    a.session.serial.lock(); defer { a.session.serial.unlock() }
    mutex.lock(); defer { mutex.unlock() }
    guard a.owner === self else { try ccError("Foreign") }
    if a.closed { return }
    try current(a)
    a.sealAdmission() // irreversible even if the following save is ambiguous
    try transaction { get("request_root",a.id)!["admissionClosed"] = true }
  }
  @discardableResult func closeActualRoot(_ a: CampaignControlV2Attachment) throws -> Bool {
    a.session.serial.lock(); defer { a.session.serial.unlock() }
    mutex.lock(); defer { mutex.unlock() }
    guard a.owner === self else { try ccError("Foreign") }
    if a.closed { return true }
    try current(a)
    guard a.admissionClosed else { try ccError("InvalidTransition") }
    let closed = try a.session.withFinalBarrier { try transaction { () -> Bool in
      collectResources()
      // The same serial boundary fences every native start and descendant until
      // deletion. Revoked/expired is not actual source completion. Unacked heads
      // pin their payload/result even when a resource already looks terminal.
      if ["work","settle"].contains(where: { get("request_head",slot(a.id,$0)) != nil || get("request_receipt",slot(a.id,$0)) != nil }) { return false }
      if c.row("bootstrap")?.s("rootId") == a.id { return false }
      for table in ["participant","permit","barrier"] {
        if all(table).contains(where: { $0.s("rootId") == a.id }) { return false }
      }
      for lane in ["work","settle"] { state.row("request_lane")?.removeObject(forKey:slot(a.id,lane)) }
      for producer in ["dartRoot","nativeDispatcher"] { state.row("request_ticket")?.removeObject(forKey:slot(a.id,producer)) }
      state.row("request_root")?.removeObject(forKey:a.id)
      return true
    }
    // No new callback can revive the object; a failed save leaves it sealed and
    // Fault rather than fabricating a successful close or a new authority.
    }
    if closed { a.finishClosure(); attachments.removeValue(forKey:a.id) }
    return closed
  }
  func detached(_ a: CampaignControlV2Attachment) throws {
    if a.closed && a.owner === self { return }
    try closeAdmission(a)
    try transaction {
      for p in all("participant") where p.s("rootId") == a.id { try revoke(p) }
    }
    // Detach with active/unconfirmed source work retains the root. A normal root
    // closes only after its original owned-end callbacks and ACKs have completed.
    // Detach seals/revokes only; it cannot supply original owned completion.
  }
  // Native conditional release of its own internal stops. Runs inside the
  // caller's serial/transaction boundary after mismatch recording, actual
  // ends/closes, ACKs and the guaranteed finish drain — never on a timer and
  // never waiting for another owner. Only origin native_db_reset rows qualify;
  // unknown rows never auto-confirm. The DB fence and bound/target are
  // preserved by construction (untouched here). Release is Released plus the
  // actual confirmation together; later no-reference GC removes the row.
  // The session check covers every root affected by the stop (recorded at
  // creation), not just the creating root: a queued native callback on any
  // of them still pins the stop.
  private func tryInternalRelease() {
    for b in all("barrier") where barrierOrigin(b) == "native_db_reset" && !b.b("actualReleaseConfirmed") {
      guard all("participant").allSatisfy({ ["Ended","Fenced"].contains($0.s("state")) }) else { continue }
      guard !all("permit").contains(where: { $0.s("state") != "Closed" }) else { continue }
      var ready = true
      let affected: [String]
      if let roots = b["affectedRoots"] as? [Any] {
        affected = roots.compactMap { $0 as? String }
      } else {
        affected = [b.s("rootId")] // legacy rows predate the field: creating root only
      }
      for id in affected {
        if let a = attachments[id], !a.session.barrierReleaseReady() { ready = false; break }
      }
      guard ready else { continue }
      b["state"] = "Released"; b["actualReleaseConfirmed"] = true
    }
  }
  private func collectResources() {
    tryInternalRelease()
    var references = Set<String>()
    func scan(_ value: Any) {
      if let string = value as? String { references.insert(string) }
      else if let row = value as? [String:Any] { for v in row.values { scan(v) } }
      else if let array = value as? [Any] { for v in array { scan(v) } }
    }
    // Results pin allocated IDs until their original consumer acknowledges them.
    for row in all("request_head") { scan(row) }
    for row in all("request_receipt") { scan(row) }
    if let active = c["activeDriver"] { scan(active) }
    // Remove children/permits before ancestors. A terminal but unconfirmed or
    // referenced child remains a real reference, not merely a filtered live row.
    var changed = true
    while changed {
      changed = false
      for p in all("permit") where p.s("state") == "Closed" && p.b("actualEndConfirmed") && !references.contains(p.s("id")) {
        state.row("permit")?.removeObject(forKey:p.s("id")); changed = true
      }
      var parentRefs = references
      for p in all("permit") {
        parentRefs.insert(p.s("holderHandle")); parentRefs.insert(p.s("barrierId"))
      }
      for p in all("participant") { parentRefs.insert(p.s("parentHandle")) }
      for p in all("participant") where p.s("state") == "Ended" && p.b("actualEndConfirmed") && !parentRefs.contains(p.s("id")) {
        state.row("participant")?.removeObject(forKey:p.s("id")); changed = true
      }
      for b in all("barrier") where b.s("state") == "Released" && b.b("actualReleaseConfirmed") && !parentRefs.contains(b.s("id")) {
        state.row("barrier")?.removeObject(forKey:b.s("id")); changed = true
      }
    }
  }

#if CCV2_TESTING
  func testCapacityWait() -> Bool { capacityWait() }
  func testPutRow(_ table: String, _ id: String, _ row: Row) throws { try put(table,id,row) }
  func testState() throws -> Row { try autoreleasepool { try ccCopy(state) } }
  func testSeed(_ seed: Row) throws { try autoreleasepool { try Self.validateSaved(seed); state = try ccCopy(seed); try persist(state) } }
  func testAttachment(_ id: String) throws -> CampaignControlV2Attachment { let a = CampaignControlV2Attachment(testId:id); try installAttachment(a); return a }
  func testEpoch(_ epoch: String) throws { guard attachments.isEmpty else { try ccError("Foreign") }; c["ledgerEpoch"] = epoch }
  func testSigningKey(_ data: Data) { signingKey = SymmetricKey(data:data) }
  var rollbackBeforeReceipt = false
  var faultAfterDurableCommit = false
#endif
  private func execute(_ m: String, _ a: Row, _ e: String) throws -> Row {
    if m == "beginBootstrap" {
      guard c.s("health") == "Recovering" else { try ccError("InvalidTransition") }
      if c["bootstrap"] != nil { return result("Busy") }
      let b: Row = ["id":ccUUID(),"rootId":e,"consumerOwner":executingConsumer,"producer":executingProducer]; c["bootstrap"] = b; return result("Granted",true,["capability":b.s("id")])
    }
    if m == "bootstrapActualEnd" {
      guard let bootstrap = c.row("bootstrap"), bootstrap.s("rootId") == e,
        bootstrap.s("consumerOwner") == executingConsumer, bootstrap.s("producer") == executingProducer,
        bootstrap.s("id") == a.s("capability") else { try ccError("Foreign") }
      c.removeObject(forKey:"bootstrap"); return result("Ended")
    }
    if m == "bootstrapDbVerified" {
      guard c.s("health") == "Recovering" else { try ccError("InvalidTransition") }
      guard let b = c.row("bootstrap"), b.s("rootId") == e, b.s("consumerOwner") == executingConsumer, b.s("producer") == executingProducer, b.s("id") == a.s("capability") else { try ccError("Foreign") }
      if c.s("resetState") != "Ready", c["resetTargetUuid"] != nil, c.s("resetTargetUuid") != a.s("dbUuid") { try ccError("StorageWait") }
      b["verified"] = true
      c["boundDbUuid"] = a.s("dbUuid"); c["resetState"] = "Ready"; c["health"] = "Ready"; c.removeObjects(forKeys:["resetTargetUuid"]); return result("Ready",false,["boundDbUuid":c.s("boundDbUuid"),"health":"Ready"])
    }
    let allowReset: Set<String> = ["end","heartbeat","revoke","actualTxnEnd","abandonWrite","closeProtected","acquireStop","renewStop","releaseStop","drain","beginProtected","enterProtected","dbResetBegin","dbResetComplete","dbResetObserved","finishDriverWithoutPlan"]
    try ready(allowReset.contains(m))
    switch m {
    case "enterOrCoalesceDriver":
      try bound(a); if try stopped() { return result("Stopped") }
      if c["activeDriver"] != nil { return result("Coalesced") }
      let p = try reserve(e,a.s("dbUuid"),"driver",nil,true); c["activeDriver"] = p.s("id"); return result("Reserved",false,["handle":p.s("id")])
    case "reserveUnit":
      try bound(a); if try stopped() { return result("Stopped") }
      let parent = try own("participant",a.s("parentHandle"),e,parentAccess:true)
      guard parent.s("unit") == "driver", parent.s("state") == "Running", parent.s("dbUuid") == a.s("dbUuid") else { try ccError("InvalidTransition") }
      let p = try reserve(e,a.s("dbUuid"),a.s("unit"),parent.s("id"),a.b("covered"))
      return result("Reserved",false,["handle":p.s("id")])
    case "enterUnit":
      let p = try own("participant",a.s("handle"),e)
      if p.s("state") != "Reserved" { return result(p.s("state") == "Running" ? "AlreadyEntered" : p.s("state")) }
      if try stopped() || c.s("boundDbUuid") != p.s("dbUuid") || !ancestorsAdmit(p) { try revoke(p); return result("Stopped") }
      p["state"] = "Running"; return result("Running",true,["handle":p.s("id")])
    case "heartbeat":
      let p = try own("participant",a.s("handle"),e), cancel = p.b("revokeRequested") || ["Revoking","Fenced"].contains(p.s("state"))
      return result(cancel && p.s("state") == "Running" ? "Revoking" : p.s("state"),false,["cancelRequested":cancel])
    case "revoke":
      let p = try own("participant",a.s("handle"),e); try revoke(p); return result(p.s("state"))
    case "end":
      let p = try own("participant",a.s("handle"),e)
      if p.s("state") == "Ended", p.b("actualEndConfirmed") { return result("Ended") }
      if !canEnd(p) { return result("Busy") }; end(p,p.s("state") == "Reserved" ? "never_entered" : "actual_end"); collectResources(); return result("Ended")
    case "beginWrite":
      let p = try own("participant",a.s("handle"),e,parentAccess:true); try bound(a)
      if try stopped() || p.s("state") != "Running" || !p.b("covered") || p.s("dbUuid") != a.s("dbUuid") || !ancestorsAdmit(p) { return result("Stopped") }
      let id = ccUUID(); try put("permit",id,["id":id,"rootId":e,"processEpoch":processEpoch,"holderHandle":p.s("id"),"dbUuid":p.s("dbUuid"),"kind":"business_write","state":"Granted","consumerOwner":executingConsumer,"producer":executingProducer,"actualEndConfirmed":false]); return result("Granted",false,["permitId":id])
    case "enterWrite", "enterProtected":
      let p = try own("permit",a.s("permitId"),e), business = p.s("kind") == "business_write"
      guard business == (m == "enterWrite") else { try ccError("Invalid") }
      if p.s("state") != "Granted" { return result(p.s("state") == "InUse" ? "AlreadyEntered" : "Closed") }
      let ok: Bool
      if business {
        if let holder = get("participant",p.s("holderHandle")) {
          ok = try !stopped() && c.s("resetState") == "Ready" && holder.s("state") == "Running" && ancestorsAdmit(holder) && p.s("dbUuid") == c.s("boundDbUuid")
        } else { ok = false }
      }
      else { let b = get("barrier",p.s("barrierId")); ok = b?.s("state") == "Held" && b?.s("rootId") == e && b?.n("generation") == p.n("generation") && p.s("dbUuid") == c.s("boundDbUuid") }
      if !ok { try close(p); return result("Closed") }; p["state"] = "InUse"; return result("InUse",true)
    case "actualTxnEnd", "closeProtected", "abandonWrite":
      let p = try own("permit",a.s("permitId"),e)
      guard (p.s("kind") == "business_write") == (m != "closeProtected") else { try ccError("Invalid") }
      if p.s("state") == "Closed" { p["actualEndConfirmed"] = true; collectResources(); return result("Closed") }
      guard p.s("state") == (m == "abandonWrite" ? "Granted" : "InUse") else { try ccError("InvalidTransition") }
      try close(p,actual:true); collectResources(); return result("Closed")
    case "acquireStop":
      if let old = try barrier() {
        if old.s("state") == "Held" || !permits(protection:true).isEmpty {
          if old.s("state") == "Held", ccExact(old.s("ownerId"),a.s("ownerId")), old.s("rootId") == e, old.s("consumerOwner") == executingConsumer, old.s("producer") == executingProducer { return result("Held",false,["barrierId":old.s("id"),"generation":old.n("generation"),"deadlineElapsedMs":old.n("deadlineElapsedMs")]) }
          return result("Busy")
        }
        old["state"] = "Released"
      }
      try bump("barrierGeneration"); let id = ccUUID(), gen = c.n("barrierGeneration"), deadline = try self.deadline(after:a.n("ttlMs"))
      try put("barrier",id,["id":id,"rootId":e,"processEpoch":processEpoch,"ownerId":a.s("ownerId"),"generation":gen,"state":"Held","deadlineElapsedMs":deadline,"consumerOwner":executingConsumer,"producer":executingProducer,"actualReleaseConfirmed":false,"origin":"ordinary_owner"])
      for p in all("participant") { try revoke(p) }; return result("Held",false,["barrierId":id,"generation":gen,"deadlineElapsedMs":deadline])
    case "renewStop":
      let b = try barrierOwned(a,e,held:false)
      if b.s("state") != "Held" { return result("Lost") }; b["deadlineElapsedMs"] = try deadline(after:a.n("ttlMs")); return result("Held",false,["deadlineElapsedMs":b.n("deadlineElapsedMs")])
    case "releaseStop":
      let b = try barrierOwned(a,e,held:false)
      if b.s("state") == "Released" { b["actualReleaseConfirmed"] = true; return result("Released") }
      if all("permit").contains(where: { $0.s("barrierId") == b.s("id") && ($0.s("state") != "Closed" || !$0.b("actualEndConfirmed")) }) { return result("Busy") }
      b["state"] = "Released"; b["actualReleaseConfirmed"] = true; return result("Released")
    case "drain": return result(try barrierOwned(a,e,held:false).s("state") == "Held" ? drained() : "NotHeld")
    case "beginProtected":
      let b = try barrierOwned(a,e,parentAccess:true); try bound(a); let kind = a.s("kind")
      if c.s("resetState") != "Ready" && kind != "db_reset" { try ccError("StorageWait") }
      if all("permit").contains(where: { $0.s("kind") != "business_write" && ($0.s("state") != "Closed" || !$0.b("actualEndConfirmed")) }) { return result("Busy") }
      let d = drained(); if d != "Drained" && !(kind == "community_prepare" && d == "DrainedFenced") { return result("Busy") }
      let id = ccUUID(); try put("permit",id,["id":id,"rootId":e,"processEpoch":processEpoch,"dbUuid":a.s("dbUuid"),"barrierId":b.s("id"),"generation":b.n("generation"),"kind":kind,"state":"Granted","consumerOwner":executingConsumer,"producer":executingProducer,"actualEndConfirmed":false]); return result("Granted",false,["permitId":id])
    case "dbResetBegin", "dbResetComplete":
      let p = try own("permit",a.s("permitId"),e), id = a.s("newDbUuid")
      guard p.s("state") == "InUse", p.s("kind") == "db_reset" else { try ccError("InvalidTransition") }
      if m == "dbResetBegin", p["resetTargetUuid"] == nil, id == c.s("boundDbUuid") { try ccError("Invalid") }
      if p["resetTargetUuid"] != nil && p.s("resetTargetUuid") != id { try ccError("InvalidTransition") }
      if p.b("resetComplete") { return result("Ready") }
      if m == "dbResetBegin" {
        if p["resetTargetUuid"] != nil { return result("InProgress") }
        p["resetTargetUuid"] = id; c["resetState"] = "InProgress"; c["resetTargetUuid"] = id; return result("InProgress")
      }
      guard c.s("resetTargetUuid") == id, p.s("resetTargetUuid") == id else { try ccError("Stale") }
      c["boundDbUuid"] = id; c["resetState"] = "Ready"; c.removeObject(forKey:"resetTargetUuid"); p["resetComplete"] = true; return result("Ready")
    case "dbResetObserved":
      let p = try own("participant",a.s("handle"),e)
      // An ended handle reports Ended without changing DB state. A handle the
      // owner already lost is Foreign via own(). Anything else below is checked
      // against the current bound before any fence change.
      if p.s("state") == "Ended" { return result("Ended") }
      guard p.s("dbUuid") == c.s("boundDbUuid") else { try ccError("Stale") }
      if a.s("observedDbUuid") == c.s("boundDbUuid") { return result(p.s("state")) }
      // A valid live mismatch from the still-owned original handle records the
      // DB fence first, whatever the participant disposition. Reserved ends as
      // never_entered afterwards; Fenced/Revoking keep their actual join duty.
      guard ["Reserved","Running","Fenced","Revoking"].contains(p.s("state")) else { return result(p.s("state")) }
      c["resetState"] = "InProgress"
      if p.s("state") == "Reserved" { try revoke(p); collectResources(); tryInternalRelease(); return result("Ended") }
      if try !stopped() {
        try bump("barrierGeneration"); let id = ccUUID()
        // Record every root affected by the revoke below: the recheck must
        // wait for all of their sessions, not just the creating root.
        var affectedRoots = Set(all("participant").map { $0.s("rootId") })
        affectedRoots.insert(e)
        try put("barrier",id,["id":id,"rootId":e,"processEpoch":processEpoch,"ownerId":"db_reset_observed","generation":c.n("barrierGeneration"),"state":"Held","deadlineElapsedMs":try deadline(after:30000),"consumerOwner":executingConsumer,"producer":executingProducer,"actualReleaseConfirmed":false,"origin":"native_db_reset","affectedRoots":Array(affectedRoots).sorted()])
      }
      for r in all("participant") { try revoke(r) }
      collectResources(); tryInternalRelease()
      return result("Stopped")
    case "finishDriverWithoutPlan":
      let p = try own("participant",a.s("handle"),e)
      guard p.s("unit") == "driver" else { try ccError("Invalid") }
      if p.s("state") == "Ended", p.b("actualEndConfirmed") { return result("Ended") }
      if !a.b("resourcesEnded") || !canEnd(p) { return result("Busy") }
      end(p,p.s("state") == "Reserved" ? "never_entered" : a.s("outcome"))
      collectResources(); return result("Ended")
    default: try ccError("Unsupported")
    }
  }
}
