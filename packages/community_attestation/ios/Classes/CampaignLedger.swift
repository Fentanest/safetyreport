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
enum CampaignFailure: Error { case code(String) }
func ccErrorEnvelope(_ error: Error) -> Row {
  let code: String
  if case CampaignFailure.code(let value) = error { code = value } else { code = "Fault" }
  // Fault includes ambiguous persistence/owner loss. A caller must resolve it;
  // false is reserved for confirmed rejection/rollback.
  return ["code":code,"accepted":code == "Fault" ? NSNull() : NSNumber(value:false),"retryable":["StorageWait","CapacityWait","Unavailable"].contains(code)]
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
  static let units: Set<String> = ["U-M2", "U-N", "U-R", "U-C.recv", "U-C.local", "U-G"]
  static func validate(_ method: String, _ a: Row) throws { try CampaignControlV2Codec.validateRPC(method,a) }
  private var attachments: [String: CampaignControlV2Attachment] = [:]
  private var signingKey = SymmetricKey(size: .bits256)
  private var executingConsumer = ""
  private var state: Row
  private let persist: (Row) throws -> Void
  private let ownerValid: () -> Bool
  private let elapsed: () -> Int64
  private let wall: () -> Int64
  let processEpoch: String
  private var fault = false
  private var c: Row { state.row("control")! }
  init(saved: Row?, processEpoch: String = ccUUID(), elapsed: @escaping () -> Int64, wall: @escaping () -> Int64, ownerValid: @escaping () -> Bool, persist: @escaping (Row) throws -> Void) throws {
    self.processEpoch = processEpoch; self.elapsed = elapsed; self.wall = wall; self.ownerValid = ownerValid; self.persist = persist
    guard elapsed() >= 0 else { throw CampaignFailure.code("Unavailable") }
    state = saved ?? ["control": Row(dictionary: ["schemaVersion":2, "ledgerEpoch":ccUUID(), "nextSeq":Int64(1), "barrierGeneration":Int64(0), "evaluationReqSeq":Int64(0), "evaluationDoneSeq":Int64(0), "controlRetryCount":Int64(0), "resetState":"Ready"])]
    try Self.validateSaved(state)
    c["schemaVersion"] = 2
    c["evaluationScheduledThrough"] = c.n("evaluationScheduledThrough")
    c["processEpoch"] = processEpoch; c["health"] = "Recovering"; c.removeObjects(forKeys: ["bootstrap", "activeDriver", "planner"])
    c["lastRecovery"] = ["participants":all("participant").count, "permits":all("permit").count, "barriers":all("barrier").count]
    for table in ["participant", "permit", "barrier", "operation_receipt", "evaluation_event"] { state[table] = Row() }
    for d in all("delivery") where d.s("state") == "Claimed" { d["state"] = "Finished"; d["finishReason"] = "process_gone" }
    // Process death removes native capabilities, not semantic outcome duties.
    for table in ["request_root", "request_lane", "request_ticket", "request_head", "request_receipt"] { state[table] = Row() }
    for o in all("pending_outcome") where o.s("state") == "awaiting" {
      o["state"] = "unreported"; o["disposition"] = Row(dictionary:["kind":"Unknown","reason":"body_start_unknown","preparationEnded":true,"childrenEnded":true])
    }
    collect(); try persist(state)
    for _ in 0..<2 { try installAttachment(CampaignControlV2Attachment()) }
  }
  private func bump(_ k: String) throws { guard c.n(k) < Int64.max else { try ccError("Fault") }; c[k] = c.n(k)+1 }
  private func all(_ table: String) -> [Row] { (state.row(table)?.allValues ?? []).compactMap { $0 as? Row } }
  private func get(_ table: String, _ id: String) -> Row? { state.row(table)?.row(id) }
  private func put(_ table: String, _ id: String, _ row: Row) throws {
    let budget = ["request_root","request_ticket","pending_outcome"].contains(table) ? 4096 :
      (["participant","permit","barrier"].contains(table) && get(table,id) == nil ? 12288 : 16384)
    guard try ccCanonical(row).utf8.count <= budget else { try ccError("CapacityWait") }
    if state.row(table) == nil { state[table] = Row() }
    if get(table,id) == nil && (state.row(table)?.count ?? 0) >= 20000 && ["delivery","intent","unit_retry"].contains(table) { collect() }
    guard get(table,id) != nil || (state.row(table)?.count ?? 0) < 20000 else { try ccError("CapacityWait") }
    state.row(table)![id] = row
  }
  private func result(_ code: String, _ grant: Bool = false, _ values: [String: Any] = [:]) -> Row { let r = Row(dictionary: values); r["code"] = code; r["grant"] = grant; return r }
  private func own(_ table: String, _ id: String, _ engine: String) throws -> Row {
    guard let r = get(table,id), r.s("engineId") == engine, r.s("processEpoch") == processEpoch else { try ccError("Foreign") }; return r
  }
  private func permits(_ handle: String? = nil, protection: Bool? = nil) -> [Row] {
    all("permit").filter { $0.s("state") != "Closed" && (handle == nil || $0.s("holderHandle") == handle) && (protection == nil || ($0.s("kind") != "business_write") == protection) }
  }
  private func children(_ id: String) -> [Row] { all("participant").filter { $0.s("parentHandle") == id && $0.s("state") != "Ended" } }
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
  private func barrierOwned(_ a: Row, _ e: String, held: Bool = true) throws -> Row {
    let b = try own("barrier",a.s("barrierId"),e)
    guard ccExact(b.s("ownerId"),a.s("ownerId")), b.n("generation") == a.n("generation") else { try ccError("Foreign") }
    guard !held || b.s("state") == "Held" else { try ccError("InvalidTransition") }; return b
  }
  private func clearSlots(_ id: String) {
    for k in ["activeDriver", "planner"] where c.s(k) == id { c.removeObject(forKey:k) }
  }
  private func evaluation(_ event: String, delay: Int64 = 30000, record: Bool = true) throws {
    // The accepted lane cursor is the request deduplicator; no per-event history.
    try bump("evaluationReqSeq")
    guard wall() <= Int64.max-delay else { try ccError("Fault") }
    c["evaluationDueMs"] = min(c["evaluationDueMs"] == nil ? Int64.max : c.n("evaluationDueMs"), wall()+delay)
  }
  private func revoke(_ p: Row) throws {
    if p.s("state") == "Ended" { return }
    let id = p.s("id"); p["revokeRequested"] = true
    for r in permits(id) where r.s("state") == "Granted" { r["state"] = "Closed" }
    if p.s("state") == "Reserved" { p["state"] = "Ended"; p["endReason"] = "never_entered" }
    else if p.s("state") == "Running" && p.b("covered") { p["state"] = permits(id).isEmpty ? "Fenced" : "Revoking" }
    if ["Ended", "Fenced"].contains(p.s("state")) { clearSlots(id) }
    if p.s("unit") == "driver" && p.s("state") != "Running", !p.b("evaluationRequested") {
      p["evaluationRequested"] = true; try evaluation("revoke:\(id)",record:false)
    }
    for ch in children(id) { try revoke(ch) }
    if p.s("unit") == "driver" && p.s("state") != "Running" { try scheduleEvaluation() }
  }
  private func close(_ p: Row) throws {
    p["state"] = "Closed"
    if let holder = get("participant",p.s("holderHandle")), holder.s("state") == "Revoking", permits(holder.s("id")).isEmpty {
      holder["state"] = "Fenced"; clearSlots(holder.s("id"))
      if holder.s("unit") == "driver" {
        if !holder.b("evaluationRequested") { holder["evaluationRequested"] = true; try evaluation("revoke:\(holder.s("id"))",record:false) }
        try scheduleEvaluation()
      }
    }
  }
  private func drained() -> String {
    if !permits(protection:false).isEmpty { return "Timeout" }
    let ps = all("participant").filter { $0.s("state") != "Ended" }
    return ps.isEmpty ? "Drained" : ps.allSatisfy { $0.s("state") == "Fenced" } ? "DrainedFenced" : "Timeout"
  }
  private func reserve(_ e: String, _ db: String, _ unit: String, _ parent: String?, _ covered: Bool) throws -> Row {
    let p: Row = ["id":ccUUID(), "engineId":e, "processEpoch":processEpoch, "dbUuid":db, "unit":unit, "parentHandle":parent as Any? ?? NSNull(), "covered":covered, "state":"Reserved"]
    try put("participant",p.s("id"),p); return p
  }
  private func canEnd(_ p: Row) -> Bool { permits(p.s("id")).isEmpty && children(p.s("id")).isEmpty }
  private func end(_ p: Row, _ reason: String) {
    p["state"] = "Ended"; p["endReason"] = reason; clearSlots(p.s("id"))
    for d in all("delivery") where d.s("driverHandle") == p.s("id") && d.s("state") == "Claimed" { d["state"] = "Finished"; d["finishReason"] = reason }
  }
  private func snapshot(_ e: String) throws -> Row {
    result(c.s("health"), false, ["health":c.s("health"), "ledgerEpoch":c.s("ledgerEpoch"), "processEpoch":processEpoch, "processIncarnation":processEpoch, "engineId":e, "boundDbUuid":c["boundDbUuid"] ?? NSNull(), "resetState":c.s("resetState"), "needsEvaluation":c.n("evaluationReqSeq") > c.n("evaluationDoneSeq"), "evaluationReqSeq":c.n("evaluationReqSeq"), "evaluationDueMs":c["evaluationDueMs"] ?? NSNull(), "capacityWait":capacityWait(), "lastRecovery":c["lastRecovery"] ?? NSNull(), "pendingEffects":all("delivery").filter { ["Pending", "Applying"].contains($0.s("state")) }.count, "barrier":try barrier() as Any? ?? NSNull()])
  }
  private func backoff(_ n: Int64) -> Int64 { min(30000 << max(0,min(n-1,5)),900000) }
  private func retire() {
    if let old = get("intent",c.s("currentIntent")) {
      old["state"] = "Obsolete"
      for d in all("delivery") where d.s("intentId") == old.s("id") && ["Pending","Applying","Applied"].contains(d.s("state")) { d["state"] = "Retired" }
    }
  }
  private func scheduleEvaluation() throws {
    // Settle only records demand. iOS has no background wake registration.
  }
  func foregroundDrain() throws {
    try transaction {
      guard c.s("health") == "Ready", c.n("evaluationReqSeq") > c.n("evaluationDoneSeq"),
        c["evaluationDueMs"] != nil, c["activeDriver"] == nil, try !stopped() else { return }
      guard !all("pending_outcome").contains(where: { ["awaiting","unreported"].contains($0.s("state")) }) else { return }
      let due = c.n("evaluationDueMs"), sample = wall()
      _ = try plan(due > sample ? "At" : "Ready",due:due,sample:sample,constraints:["batteryNotLow":false],db:c.s("boundDbUuid"))
    }
  }
  private func plan(_ semantic: String, due: Any?, sample: Int64, constraints: Any, db: String) throws -> Row {
    let old = get("intent",c.s("currentIntent"))
    if let old = old, old.s("state") == "Consumed", c["activeDriver"] != nil {
      try evaluation("consumed:\(old.s("id")):\(c.s("activeDriver"))"); return result("Coalesced")
    }
    let oldConstraints = try old?["constraints"].map { try ccCanonical($0) }
    let encodedConstraints = try ccCanonical(constraints)
    let same = old?.s("state") == "Current" && old?.s("dbUuid") == db && oldConstraints == encodedConstraints && ((semantic == "None" && old?.s("semantic") == "None") || (semantic == "Ready" && old?.s("semantic") != "None" && (old?.n("absDueMs") ?? Int64.max) <= sample) || (semantic == "At" && old?.s("semantic") == "At" && old?.n("absDueMs") == (due as? NSNumber)?.int64Value))
    let i: Row
    if same, let old = old { i = old }
    else {
      retire(); i = ["id":ccUUID(),"dbUuid":db,"semantic":semantic,"absDueMs":semantic == "Ready" ? sample : due ?? NSNull(),"constraints":constraints,"state":"Current"]
      i["canonicalPayloadDigest"] = try ccDigest(ccCanonical(["db_uuid":db,"semantic":semantic,"abs_due_ms":i["absDueMs"]!,"task":"community-campaign-wake","constraints":constraints,"protocol_version":1]))
      try put("intent",i.s("id"),i); c["currentIntent"] = i.s("id")
    }
    if semantic == "None" { return result("Published",false,["intentId":i.s("id")]) }
    var d = same ? all("delivery").last { $0.s("intentId") == i.s("id") && !["Retired","Finished"].contains($0.s("state")) } : nil
    if d == nil {
      let n = c.n("nextSeq"); guard n > 0 && n < Int64.max else { try ccError("Fault") }
      d = ["id":String(n),"ledgerEpoch":c.s("ledgerEpoch"),"seq":n,"intentId":i.s("id"),"requestUuid":ccUUID(),"uniqueName":"ccw:\(c.s("ledgerEpoch").replacingOccurrences(of:"-",with:"")):\(String(n,radix:16))","state":"Pending"]
      c["nextSeq"] = n+1; try put("delivery",String(n),d!)
    }
    let r = d!
    return result("Published",false,["intentId":i.s("id"),"ticket":["ledgerEpoch":r.s("ledgerEpoch"),"seq":r.n("seq"),"intentId":r.s("intentId"),"requestUuid":r.s("requestUuid"),"uniqueName":r.s("uniqueName"),"absDueMs":i["absDueMs"] ?? NSNull(),"constraints":constraints]])
  }
  func detached(_ e: String) throws {
    guard !fault && ownerValid() && elapsed() >= 0 else { fault = true; try ccError("Fault") }
    do { for p in all("participant") where p.s("engineId") == e { try revoke(p) }; try persist(state) }
    catch { fault = true; throw error }
  }
  private func collect() {
    for d in all("delivery") where ["Finished","Retired"].contains(d.s("state")) && d.n("seq") < c.n("nextSeq") { state.row("delivery")?.removeObject(forKey:d.s("id")) }
    let live = Set(all("delivery").map { $0.s("intentId") })
    for i in all("intent") where i.s("id") != c.s("currentIntent") && i.s("state") == "Obsolete" && !live.contains(i.s("id")) { state.row("intent")?.removeObject(forKey:i.s("id")) }
    for r in all("unit_retry") where r.n("noProgressCount") == 0 && (r["retryAtMs"] == nil || r["retryAtMs"] is NSNull) { state.row("unit_retry")?.removeObject(forKey:r.s("id")) }
  }
  static func validateSaved(_ state: Row) throws {
    guard let c = state.row("control"), [1,2].contains(c.n("schemaVersion")),
      UUID(uuidString:c.s("ledgerEpoch")) != nil,
      ["Ready","InProgress"].contains(c.s("resetState")), c.n("nextSeq") > 0 else { try ccError("Fault") }
    for k in ["schemaVersion","nextSeq","barrierGeneration","evaluationReqSeq","evaluationDoneSeq","controlRetryCount"] {
      guard let n = c[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !["f","d"].contains(String(cString:n.objCType)), n.int64Value >= 0 else { try ccError("Fault") }
    }
    func integer(_ row: Row, _ key: String) -> Int64? {
      guard let n = row[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !["f","d"].contains(String(cString:n.objCType)) else { return nil }
      return n.int64Value
    }
    let states: [String:Set<String>] = ["participant":["Reserved","Running","Revoking","Fenced","Ended"], "permit":["Granted","InUse","Closed"], "barrier":["Held","Stale","Released"], "intent":["Current","Consumed","Obsolete"], "delivery":["Pending","Applying","Applied","Claimed","Finished","Retired"]]
    for table in ["participant","permit","barrier","intent","delivery","operation_receipt","unit_retry","evaluation_event","request_root","request_lane","request_ticket","request_head","request_receipt","pending_outcome"] {
      guard state[table] == nil || state.row(table) != nil else { try ccError("Fault") }
      guard (state.row(table)?.count ?? 0) <= 20000 else { try ccError("Fault") }
      for value in state.row(table)?.allValues ?? [] {
        guard try ccCanonical(value).utf8.count <= 16384 else { try ccError("Fault") }
        guard let r = value as? Row else { try ccError("Fault") }
        if let allowed = states[table], !allowed.contains(r.s("state")) { try ccError("Fault") }
        if table == "permit" && !["business_write","community_prepare","personal_destructive","db_reset"].contains(r.s("kind")) { try ccError("Fault") }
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
    guard let cursor = get("request_lane",slot(root,lane)), let h = get("request_head",slot(root,lane)) else { try ccError("Foreign") }
    let n = cursor.n("acceptedThrough")
    return ["acceptedThrough":n,"nextSeq": n == Int64.max ? NSNull() : NSNumber(value:n+1),"headState":h.s("state"),"sequenceExhausted":n == Int64.max]
  }
  private func current(_ attachment: CampaignControlV2Attachment) throws {
    guard attachments[attachment.id] === attachment, !attachment.closed,
      get("request_root",attachment.id) != nil else { try ccError("Foreign") }
  }
  func attach() throws -> CampaignControlV2Attachment {
    let a = CampaignControlV2Attachment()
    try installAttachment(a)
    return a
  }
  private func installAttachment(_ a: CampaignControlV2Attachment) throws {
    try transaction {
      // Two fixed native roots count against the same reservation budget.
      guard (state.row("request_root")?.count ?? 0) < 10000 else { try ccError("CapacityWait") }
      try put("request_root",a.id,["id":a.id,"generation":a.generation])
      for lane in ["work","settle"] {
        let id = slot(a.id,lane)
        try put("request_lane",id,["id":id,"acceptedThrough":Int64(0)])
        try put("request_head",id,["id":id,"state":"empty"])

      }
      for producer in ["dartRoot","nativeDispatcher"] {
        try put("request_ticket",slot(a.id,producer),["id":slot(a.id,producer),"work":Row(dictionary:["ordinal":Int64(0)]),"settle":Row(dictionary:["ordinal":Int64(0)])])
      }
    }
    attachments[a.id] = a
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
    return ["participant","permit","barrier","intent","delivery","unit_retry","pending_outcome"].contains { (state.row($0)?.count ?? 0) >= 20000 }
  }
  private func statusV2(_ a: CampaignControlV2Attachment) throws -> Row {
    let ordinals = Row()
    for lane in ["work","settle"] {
      let n = get("request_ticket",slot(a.id,"dartRoot"))!.row(lane)!.n("ordinal")
      guard n < Int64.max else { try ccError("SequenceExhausted") }; ordinals[lane] = n+1
    }
    return result(c.s("health"),false,["health":c.s("health"),"ledgerEpoch":c.s("ledgerEpoch"),"processEpoch":processEpoch,"engineId":a.id,"rootId":a.id,"generation":a.generation,"boundDbUuid":c["boundDbUuid"] ?? NSNull(),"resetState":c.s("resetState"),"needsEvaluation":c.n("evaluationReqSeq") > c.n("evaluationDoneSeq"),"evaluationReqSeq":c.n("evaluationReqSeq"),"evaluationScheduledThrough":c.n("evaluationScheduledThrough"),"evaluationDoneSeq":c.n("evaluationDoneSeq"),"evaluationDueMs":c["evaluationDueMs"] ?? NSNull(),"capacityWait":capacityWait(),"producerCapability":a.dartCapability,"nextIntentOrdinal":ordinals,"lanes":["work":try laneState(a.id,"work"),"settle":try laneState(a.id,"settle")]])
  }
  func call(_ method: String, _ args: Row, attachment a: CampaignControlV2Attachment, native: Bool = false) throws -> Row {
    try Self.validate(method,args)
    guard !fault, ownerValid(), elapsed() >= 0 else { fault = true; try ccError("Fault") }
    try current(a)
    if ["status","processIncarnation"].contains(method) { return try ccCopy(statusV2(a)) }
    if ["laneSnapshot","unitRetry"].contains(method) {
      guard args.s("rootId") == a.id, args.s("ledgerEpoch") == c.s("ledgerEpoch"), args.s("processEpoch") == processEpoch else { try ccError("Stale") }
      if method == "unitRetry" { return try ccCopy(execute(method,args,a.id)) }
      return ["protocol":2,"ledgerEpoch":c.s("ledgerEpoch"),"processEpoch":processEpoch,"rootId":a.id,"code":c.s("health"),"grant":false,"lane":args.s("lane"),"state":try laneState(a.id,args.s("lane"))]
    }
    return try transaction {
      try current(a); try expire()
      if ["status","processIncarnation"].contains(method) { return try ccCopy(statusV2(a)) }
      if method == "laneSnapshot" || method == "unitRetry" || method == "closeRoot" {
        guard args.s("rootId") == a.id, args.s("ledgerEpoch") == c.s("ledgerEpoch"), args.s("processEpoch") == processEpoch else { try ccError("Stale") }
        if method == "laneSnapshot" { return ["protocol":2,"ledgerEpoch":c.s("ledgerEpoch"),"processEpoch":processEpoch,"rootId":a.id,"code":c.s("health"),"grant":false,"lane":args.s("lane"),"state":try laneState(a.id,args.s("lane"))] }
        if method == "unitRetry" { return try execute(method,args,a.id) }
        return try closeRoot(args,a)
      }
      if method == "issueIntentTicket" {
        try checkOwner(args,a,native:native)
        guard !a.admissionClosed || args.s("lane") == "settle" else { try ccError("Foreign") }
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
      let issuer = try ticketSlot(t), id = slot(a.id,t.s("lane")), h = get("request_head",id)!, cursor = get("request_lane",id)!, receipt = get("request_receipt",id)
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
        guard !a.admissionClosed || t.s("lane") == "settle" else { try ccError("Foreign") }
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
        guard !a.admissionClosed || t.s("lane") == "settle" else { try ccError("Foreign") }
        let command = h.row("command")!, payload = try ccCopy(command.row("payload")!)
        payload["requestId"] = t.s("requestId"); executingConsumer = t.s("consumerOwner")
        defer { executingConsumer = "" }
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
        if h.s("state") == "pinned" { return transport("AckDeferred") }
        issuer["state"] = "retired"
        try put("request_head",id,["id":id,"state":"empty"])
        state.row("request_receipt")?.removeObject(forKey:id)
        collectResources()
        return transport("Acked")
      }
      try ccError("Unsupported")
    }
  }
  private func closeRoot(_ args: Row, _ a: CampaignControlV2Attachment) throws -> Row {
    // CONTRACT WAIT: native storage coverage/revision verifier is not available.
    // Sealing admission is irrevocable; caller DTOs cannot authorize Closed/GC.
    a.sealAdmission()
    return transport("CleanupOnly")
  }
  private func collectResources() {
    // CONTRACT WAIT: terminal does not prove all domain activity has ended.
    // Only the existing delivery/intent/retry maintenance is currently allowed.
    collect()
  }
  private func endUnitWithOutcome(_ args: Row, _ engine: String) throws -> Row {
    _ = try own("participant",args.s("handle"),engine)
    // CONTRACT WAIT: operation binding + native start/suppress CAS and observed
    // storage/HTTP/native activity receipts. Never approve wire-only NotRun.
    return result("Busy")
  }
#if CCV2_TESTING
  func testCapacityWait() -> Bool { capacityWait() }
  func testState() throws -> Row { try autoreleasepool { try ccCopy(state) } }
  func testSeed(_ seed: Row) throws { try autoreleasepool { try Self.validateSaved(seed); state = try ccCopy(seed); try persist(state) } }
  func testAttachment(_ id: String) throws -> CampaignControlV2Attachment { let a = CampaignControlV2Attachment(id:id); try installAttachment(a); return a }
  func testSigningKey(_ data: Data) { signingKey = SymmetricKey(data:data) }
  var rollbackBeforeReceipt = false
  var faultAfterDurableCommit = false
#endif
  private func execute(_ m: String, _ a: Row, _ e: String) throws -> Row {
    if m == "beginBootstrap" {
      guard c.s("health") == "Recovering" else { try ccError("InvalidTransition") }
      if c["bootstrap"] != nil { return result("Busy") }
      let b: Row = ["id":ccUUID(),"engineId":e]; c["bootstrap"] = b; return result("Granted",true,["capability":b.s("id")])
    }
    if m == "bootstrapActualEnd" {
      if c.s("health") == "Recovering", let b = c.row("bootstrap"), b.s("engineId") == e, b.s("id") == a.s("capability") { c.removeObject(forKey:"bootstrap") }
      return result("Ended")
    }
    if m == "bootstrapDbVerified" {
      guard c.s("health") == "Recovering" else { try ccError("InvalidTransition") }
      guard let b = c.row("bootstrap"), b.s("engineId") == e, b.s("id") == a.s("capability") else { try ccError("Foreign") }
      if c.s("resetState") != "Ready", c["resetTargetUuid"] != nil, c.s("resetTargetUuid") != a.s("dbUuid") { try ccError("StorageWait") }
      c["bootstrapVerified"] = Row(dictionary:["engineId":e,"requestId":a.s("requestId"),"capability":a.s("capability"),"dbUuid":a.s("dbUuid")])
      c["boundDbUuid"] = a.s("dbUuid"); c["resetState"] = "Ready"; c["health"] = "Ready"; c.removeObjects(forKeys:["bootstrap","resetTargetUuid"]); return result("Ready",false,["boundDbUuid":c.s("boundDbUuid"),"health":"Ready"])
    }
    let allowReset: Set<String> = ["end","heartbeat","revoke","actualTxnEnd","abandonWrite","closeProtected","acquireStop","renewStop","releaseStop","drain","beginProtected","enterProtected","dbResetBegin","dbResetComplete","dbResetObserved","finishDriverWithoutPlan"]
    try ready(allowReset.contains(m))
    switch m {
    case "enterOrCoalesceDriver":
      try bound(a); if try stopped() { return result("Stopped") }
      if c["activeDriver"] != nil { try evaluation(a.s("requestId")); return result("Coalesced") }
      let p = try reserve(e,a.s("dbUuid"),"driver",nil,true); c["activeDriver"] = p.s("id"); return result("Reserved",false,["handle":p.s("id")])
    case "reserveUnit":
      try bound(a); if try stopped() { return result("Stopped") }
      if all("pending_outcome").contains(where: { ["unreported","unknown"].contains($0.s("state")) && $0.s("dbUuid") == a.s("dbUuid") && $0.s("unit") == a.s("unit") }) { return result("OutcomePending") }
      let parent = try own("participant",a.s("parentHandle"),e)
      guard parent.s("unit") == "driver", parent.s("state") == "Running", parent.s("dbUuid") == a.s("dbUuid") else { try ccError("InvalidTransition") }
      let p = try reserve(e,a.s("dbUuid"),a.s("unit"),parent.s("id"),a.b("covered"))
      p["outcomeRequired"] = a.b("outcomeRequired"); p["consumerOwner"] = executingConsumer
      if a.b("outcomeRequired") { try put("pending_outcome",p.s("id"),["id":p.s("id"),"state":"awaiting","dbUuid":p.s("dbUuid"),"unit":p.s("unit")]) }
      return result("Reserved",false,["handle":p.s("id")])
    case "enterUnit":
      let p = try own("participant",a.s("handle"),e)
      if p.s("state") != "Reserved" { return result(p.s("state") == "Running" ? "AlreadyEntered" : p.s("state")) }
      if try stopped() || c.s("boundDbUuid") != p.s("dbUuid") { try revoke(p); return result("Stopped") }
      p["state"] = "Running"; return result("Running",true,["handle":p.s("id")])
    case "heartbeat":
      let p = try own("participant",a.s("handle"),e), cancel = p.b("revokeRequested") || ["Revoking","Fenced"].contains(p.s("state"))
      return result(cancel && p.s("state") == "Running" ? "Revoking" : p.s("state"),false,["cancelRequested":cancel])
    case "revoke":
      let p = try own("participant",a.s("handle"),e); try revoke(p); return result(p.s("state"))
    case "end":
      let p = try own("participant",a.s("handle"),e)
      if p.s("state") == "Ended" { return result("Ended") }
      if p.b("outcomeRequired") { return result("Busy") }
      if !canEnd(p) { return result("Busy") }; end(p,p.s("state") == "Reserved" ? "never_entered" : "actual_end"); return result("Ended")
    case "beginWrite":
      let p = try own("participant",a.s("handle"),e); try bound(a)
      if try stopped() || p.s("state") != "Running" || !p.b("covered") || p.s("dbUuid") != a.s("dbUuid") { return result("Stopped") }
      let id = ccUUID(); try put("permit",id,["id":id,"engineId":e,"processEpoch":processEpoch,"holderHandle":p.s("id"),"dbUuid":p.s("dbUuid"),"kind":"business_write","state":"Granted"]); return result("Granted",false,["permitId":id])
    case "enterWrite", "enterProtected":
      let p = try own("permit",a.s("permitId"),e), business = p.s("kind") == "business_write"
      guard business == (m == "enterWrite") else { try ccError("Invalid") }
      if p.s("state") != "Granted" { return result(p.s("state") == "InUse" ? "AlreadyEntered" : "Closed") }
      let ok: Bool
      if business { ok = try !stopped() && c.s("resetState") == "Ready" && get("participant",p.s("holderHandle"))?.s("state") == "Running" && p.s("dbUuid") == c.s("boundDbUuid") }
      else { let b = get("barrier",p.s("barrierId")); ok = b?.s("state") == "Held" && b?.s("engineId") == e && b?.n("generation") == p.n("generation") && p.s("dbUuid") == c.s("boundDbUuid") }
      if !ok { try close(p); return result("Closed") }; p["state"] = "InUse"; return result("InUse",true)
    case "actualTxnEnd", "closeProtected", "abandonWrite":
      let p = try own("permit",a.s("permitId"),e)
      guard (p.s("kind") == "business_write") == (m != "closeProtected") else { try ccError("Invalid") }
      if p.s("state") == "Closed" { return result("Closed") }
      guard p.s("state") == (m == "abandonWrite" ? "Granted" : "InUse") else { try ccError("InvalidTransition") }
      try close(p); return result("Closed")
    case "acquireStop":
      if let old = try barrier() {
        if old.s("state") == "Held" || !permits(protection:true).isEmpty {
          if old.s("state") == "Held", ccExact(old.s("ownerId"),a.s("ownerId")), old.s("engineId") == e { return result("Held",false,["barrierId":old.s("id"),"generation":old.n("generation"),"deadlineElapsedMs":old.n("deadlineElapsedMs")]) }
          return result("Busy")
        }
        old["state"] = "Released"
      }
      guard elapsed() <= Int64.max-a.n("ttlMs") else { try ccError("Fault") }; try bump("barrierGeneration"); let id = ccUUID(), gen = c.n("barrierGeneration"), deadline = elapsed()+a.n("ttlMs")
      try put("barrier",id,["id":id,"engineId":e,"processEpoch":processEpoch,"ownerId":a.s("ownerId"),"generation":gen,"state":"Held","deadlineElapsedMs":deadline])
      for p in all("participant") { try revoke(p) }; return result("Held",false,["barrierId":id,"generation":gen,"deadlineElapsedMs":deadline])
    case "renewStop":
      let b = try barrierOwned(a,e,held:false)
      if b.s("state") != "Held" { return result("Lost") }; guard elapsed() <= Int64.max-a.n("ttlMs") else { try ccError("Fault") }; b["deadlineElapsedMs"] = elapsed()+a.n("ttlMs"); return result("Held",false,["deadlineElapsedMs":b.n("deadlineElapsedMs")])
    case "releaseStop":
      let b = try barrierOwned(a,e,held:false)
      if b.s("state") == "Released" { return result("Released") }
      if permits(protection:true).contains(where: { $0.s("barrierId") == b.s("id") }) { return result("Busy") }
      b["state"] = "Released"; try evaluation(a.s("requestId"),record:false); try scheduleEvaluation(); return result("Released")
    case "drain": return result(try barrierOwned(a,e,held:false).s("state") == "Held" ? drained() : "NotHeld")
    case "beginProtected":
      let b = try barrierOwned(a,e); try bound(a); let kind = a.s("kind")
      if c.s("resetState") != "Ready" && kind != "db_reset" { try ccError("StorageWait") }
      if !permits(protection:true).isEmpty { return result("Busy") }
      let d = drained(); if d != "Drained" && !(kind == "community_prepare" && d == "DrainedFenced") { return result("Busy") }
      let id = ccUUID(); try put("permit",id,["id":id,"engineId":e,"processEpoch":processEpoch,"dbUuid":a.s("dbUuid"),"barrierId":b.s("id"),"generation":b.n("generation"),"kind":kind,"state":"Granted"]); return result("Granted",false,["permitId":id])
    case "dbResetBegin", "dbResetComplete":
      let p = try own("permit",a.s("permitId"),e), id = a.s("newDbUuid")
      guard p.s("state") == "InUse", p.s("kind") == "db_reset" else { try ccError("InvalidTransition") }
      if m == "dbResetBegin", p["resetTargetUuid"] == nil, id == c.s("boundDbUuid") { try ccError("Invalid") }
      if p["resetTargetUuid"] != nil && p.s("resetTargetUuid") != id { try ccError("InvalidTransition") }
      if p.b("resetComplete") { return result("Ready") }
      if m == "dbResetBegin" {
        if p["resetTargetUuid"] != nil { return result("InProgress") }
        p["resetTargetUuid"] = id; retire(); c["resetState"] = "InProgress"; c["resetTargetUuid"] = id; return result("InProgress")
      }
      guard c.s("resetTargetUuid") == id, p.s("resetTargetUuid") == id else { try ccError("Stale") }
      c["boundDbUuid"] = id; c["resetState"] = "Ready"; c.removeObject(forKey:"resetTargetUuid"); try evaluation(a.s("requestId"),record:false); p["resetComplete"] = true; return result("Ready")
    case "dbResetObserved":
      let p = try own("participant",a.s("handle"),e)
      if ["Ended","Fenced","Revoking"].contains(p.s("state")) { return result(p.s("state")) }
      if p.s("state") == "Reserved" { try revoke(p); return result("Ended") }
      guard p.s("dbUuid") == c.s("boundDbUuid") else { try ccError("Stale") }
      if a.s("observedDbUuid") == c.s("boundDbUuid") { return result(p.s("state")) }
      retire(); c["resetState"] = "InProgress"
      if try !stopped() {
        try bump("barrierGeneration"); let id = ccUUID()
        try put("barrier",id,["id":id,"engineId":e,"processEpoch":processEpoch,"ownerId":"db_reset_observed","generation":c.n("barrierGeneration"),"state":"Held","deadlineElapsedMs":elapsed()+30000])
      }
      for r in all("participant") { try revoke(r) }; try evaluation(a.s("requestId"),record:false); return result("Stopped")
    case "requestEvaluation":
      try bound(a); try evaluation(a.s("requestId"),record:false); return result("Ready",false,["evaluationReqSeq":c.n("evaluationReqSeq"),"evaluationDueMs":c["evaluationDueMs"] ?? NSNull()])
    case "acquirePlanner":
      let p = try own("participant",a.s("handle"),e)
      if try stopped() || p.s("state") != "Running" || p.s("unit") != "driver" || c.s("activeDriver") != p.s("id") { return result("Stopped") }
      if c["planner"] != nil && c.s("planner") != p.s("id") { return result("Busy") }
      c["planner"] = p.s("id"); return result("Granted",false,["plannerHandle":p.s("id"),"sampleRevision":c.n("evaluationReqSeq")])
    case "releasePlanner":
      let p = try own("participant",a.s("handle"),e)
      if c.s("planner") == p.s("id") { c.removeObject(forKey:"planner") }; return result("Released")
    case "publishPlan", "finishDriverWithPlan":
      let p = try own("participant",a.s("handle"),e); try bound(a)
      guard try !stopped(), p.s("state") == "Running", c.s("planner") == p.s("id"), c.s("activeDriver") == p.s("id") else { try ccError("InvalidTransition") }
      if all("pending_outcome").contains(where: { ["awaiting","unreported","unknown"].contains($0.s("state")) }) { return result("OutcomePending") }
      if m == "finishDriverWithPlan" {
        if !a.b("resourcesEnded") || !canEnd(p) { return result("Busy") }
        if a.n("sampleRevision") != c.n("evaluationReqSeq") { return result("RetryPlan") }
        end(p,"planned"); c["evaluationDoneSeq"] = c.n("evaluationReqSeq"); c["controlRetryCount"] = Int64(0); c.removeObject(forKey:"evaluationDueMs")
      }
      return try plan(a.s("semantic"),due:a["absDueMs"],sample:a.n("sampleNowMs"),constraints:a["constraints"]!,db:a.s("dbUuid"))
    case "finishDriverWithoutPlan":
      let p = try own("participant",a.s("handle"),e), active = c.s("activeDriver") == a.s("handle")
      guard p.s("unit") == "driver" else { try ccError("Invalid") }
      if p.s("state") == "Ended" { return result("Ended") }
      if !a.b("resourcesEnded") || !canEnd(p) { return result("Busy") }
      end(p,p.s("state") == "Reserved" ? "never_entered" : a.s("outcome"))
      if active {
        let k = a.s("outcome") == "failed" ? min(c.n("controlRetryCount")+1,6) : c.n("controlRetryCount")
        c["controlRetryCount"] = k
        try evaluation(a.s("requestId"),delay:a.s("outcome") == "failed" ? backoff(k) : 30000,record:false); try scheduleEvaluation()
      }
      return result("Ended")
    case "unitRetry":
      try bound(a)
      let key = ccDigest(a.s("dbUuid")+"|"+a.s("unit")+"|"+a.s("workIdentity"))
      let r = (get("unit_retry",key)?.mutableCopy() as? Row) ?? ["noProgressCount":Int64(0)]
      r.removeObject(forKey:"id"); r["retryAtMs"] = r["retryAtMs"] ?? NSNull(); r["outcomePending"] = all("pending_outcome").contains { ["awaiting","unreported","unknown"].contains($0.s("state")) && $0.s("dbUuid") == a.s("dbUuid") && $0.s("unit") == a.s("unit") }; r["code"] = "Ready"; r["grant"] = false; return r
    case "endUnitWithOutcome": return try endUnitWithOutcome(a,e)
    case "recordUnitOutcome":
      // CONTRACT WAIT: never discard a pending descriptor or infer NotRun.
      return result("OutcomePending",false,["semanticState":"unreported"])
    case "repairPendingDeliveries":
      let tickets = all("delivery").filter { ["Pending","Applying","Applied"].contains($0.s("state")) }.prefix(Int(a.n("limit"))).map { $0.s("id") }
      return result(tickets.isEmpty ? "Ready" : "ScheduleWait",false,["tickets":tickets,"effects":tickets.map { _ in "ScheduleWait" },"unsupportedReason":"이 기기에서는 앱을 닫은 뒤 자동 실행을 아직 지원하지 않아요."])
    default: try ccError("Unsupported")
    }
  }
}
