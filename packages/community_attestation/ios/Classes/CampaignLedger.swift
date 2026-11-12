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
func ccError(_ code: String) throws -> Never { throw CampaignFailure.code(code) }
func ccExact(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
func ccCopy(_ row: Row) throws -> Row {
  try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject:row), options:.mutableContainers) as! Row
}
func ccUUID() -> String { UUID().uuidString.lowercased() }
func ccDigest(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
func ccCanonical(_ v: Any) throws -> String { String(data: try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed]), encoding: .utf8)! }
extension NSMutableDictionary {
  func s(_ k: String) -> String { self[k] as? String ?? "" }
  func n(_ k: String) -> Int64 { (self[k] as? NSNumber)?.int64Value ?? 0 }
  func b(_ k: String) -> Bool { (self[k] as? NSNumber)?.boolValue ?? false }
  func row(_ k: String) -> Row? { self[k] as? Row }
}

final class CampaignLedger {
  static let fields: [String: String] = [
    "status":"", "processIncarnation":"", "beginBootstrap":"",
    "bootstrapActualEnd":"capability", "bootstrapDbVerified":"capability dbUuid",
    "enterOrCoalesceDriver":"dbUuid", "reserveUnit":"dbUuid parentHandle unit covered",
    "enterUnit":"handle", "heartbeat":"handle", "revoke":"handle", "end":"handle",
    "acquirePlanner":"handle", "releasePlanner":"handle", "beginWrite":"handle dbUuid",
    "enterWrite":"permitId", "abandonWrite":"permitId", "actualTxnEnd":"permitId", "enterProtected":"permitId", "closeProtected":"permitId",
    "acquireStop":"ownerId ttlMs", "renewStop":"barrierId ownerId generation ttlMs", "releaseStop":"barrierId ownerId generation", "drain":"barrierId ownerId generation",
    "beginProtected":"barrierId ownerId generation dbUuid kind", "dbResetBegin":"permitId newDbUuid", "dbResetComplete":"permitId newDbUuid", "dbResetObserved":"handle observedDbUuid",
    "requestEvaluation":"dbUuid eventId", "publishPlan":"handle dbUuid semantic sampleNowMs constraints", "finishDriverWithPlan":"handle dbUuid semantic sampleNowMs constraints sampleRevision resourcesEnded",
    "finishDriverWithoutPlan":"handle resourcesEnded outcome", "repairPendingDeliveries":"limit", "recordUnitOutcome":"handle workIdentity outcomeId outcome nowMs", "unitRetry":"dbUuid unit workIdentity"
  ]
  static let units: Set<String> = ["U-M2", "U-N", "U-R", "U-C.recv", "U-C.local", "U-G"]
  static func validate(_ method: String, _ a: Row) throws {
    guard let fields = fields[method] else { try ccError("Unsupported") }
    var required = Set(fields.split(separator: " ").map(String.init)); required.insert("protocol")
    if !["status", "processIncarnation", "unitRetry"].contains(method) { required.insert("requestId") }
    if !["status", "processIncarnation", "beginBootstrap"].contains(method) { required.formUnion(["ledgerEpoch", "processEpoch"]) }
    if ["publishPlan", "finishDriverWithPlan"].contains(method) {
      guard ["Ready", "At", "None"].contains(a.s("semantic")) else { try ccError("Invalid") }
      if a.s("semantic") == "At" { required.insert("absDueMs") }
    }
    guard Set(a.allKeys.compactMap { $0 as? String }) == required, a.count == required.count else { try ccError("Invalid") }
    let numbers: Set<String> = ["protocol", "ttlMs", "generation", "sampleNowMs", "sampleRevision", "absDueMs", "limit", "nowMs"]
    let flags: Set<String> = ["covered", "resourcesEnded"]
    let uuids: Set<String> = ["requestId", "ledgerEpoch", "processEpoch", "dbUuid", "newDbUuid", "observedDbUuid", "capability", "parentHandle", "handle", "permitId", "barrierId", "eventId", "outcomeId"]
    for k in required {
      if numbers.contains(k) {
        guard let n = a[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !["f", "d"].contains(String(cString: n.objCType)), n.int64Value >= 0 else { try ccError("Invalid") }
      } else if flags.contains(k) {
        guard let n = a[k] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { try ccError("Invalid") }
      } else if k == "constraints" {
        guard let r = a[k] as? [String: Any], r.count == 1, let n = r["batteryNotLow"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { try ccError("Invalid") }
      } else if k == "observedDbUuid" && a[k] is NSNull { continue }
      else {
        guard let s = a[k] as? String, !s.isEmpty, s.utf16.count <= 256 else { try ccError("Invalid") }
        if uuids.contains(k), UUID(uuidString: s)?.uuidString.lowercased() != s { try ccError("Invalid") }
      }
    }
    guard a.n("protocol") == 1 else { try ccError("Invalid") }
    if a["ttlMs"] != nil && !(1000...300000).contains(a.n("ttlMs")) { try ccError("Invalid") }
    if a["limit"] != nil && !(1...20).contains(a.n("limit")) { try ccError("Invalid") }
    if a["generation"] != nil && a.n("generation") == 0 { try ccError("Invalid") }
    if a.s("semantic") == "At" && a.n("absDueMs") <= a.n("sampleNowMs") { try ccError("Invalid") }
    if a["unit"] != nil && !units.contains(a.s("unit")) { try ccError("Invalid") }
    if a["kind"] != nil && !["community_prepare", "personal_destructive", "db_reset"].contains(a.s("kind")) { try ccError("Invalid") }
    if method == "finishDriverWithoutPlan" && !["stopped", "failed", "yield"].contains(a.s("outcome")) { try ccError("Invalid") }
    if method == "recordUnitOutcome" && !["Progress", "Yield", "NoProgress", "WaitExternal", "Blocked"].contains(a.s("outcome")) { try ccError("Invalid") }
  }
  private var state: Row
  private let persist: (Row) throws -> Void
  private let ownerValid: () -> Bool
  private let elapsed: () -> Int64
  private let wall: () -> Int64
  let processEpoch: String
  private var fault = false
  private var pressure = false
  private var maintenanceTicks = 0
  private var c: Row { state.row("control")! }
  init(saved: Row?, processEpoch: String = ccUUID(), elapsed: @escaping () -> Int64, wall: @escaping () -> Int64, ownerValid: @escaping () -> Bool, persist: @escaping (Row) throws -> Void) throws {
    self.processEpoch = processEpoch; self.elapsed = elapsed; self.wall = wall; self.ownerValid = ownerValid; self.persist = persist
    guard elapsed() >= 0 else { throw CampaignFailure.code("Unavailable") }
    state = saved ?? ["control": Row(dictionary: ["schemaVersion":1, "ledgerEpoch":ccUUID(), "nextSeq":Int64(1), "barrierGeneration":Int64(0), "evaluationReqSeq":Int64(0), "evaluationDoneSeq":Int64(0), "controlRetryCount":Int64(0), "resetState":"Ready"])]
    try Self.validateSaved(state)
    c["processEpoch"] = processEpoch; c["health"] = "Recovering"; c.removeObjects(forKeys: ["bootstrap", "activeDriver", "planner"])
    c["lastRecovery"] = ["participants":all("participant").count, "permits":all("permit").count, "barriers":all("barrier").count]
    for table in ["participant", "permit", "barrier", "operation_receipt", "evaluation_event"] { state[table] = Row() }
    for d in all("delivery") where d.s("state") == "Claimed" { d["state"] = "Finished"; d["finishReason"] = "process_gone" }
    collect(); try bump("evaluationReqSeq"); try persist(state)
  }
  private func bump(_ k: String) throws { guard c.n(k) < Int64.max else { try ccError("Fault") }; c[k] = c.n(k)+1 }
  private func all(_ table: String) -> [Row] { (state.row(table)?.allValues ?? []).compactMap { $0 as? Row } }
  private func get(_ table: String, _ id: String) -> Row? { state.row(table)?.row(id) }
  private func put(_ table: String, _ id: String, _ row: Row) throws {
    guard try ccCanonical(row).utf8.count <= 16384 else { try ccError("CapacityWait") }
    if state.row(table) == nil { state[table] = Row() }
    if get(table,id) == nil && all(table).count >= 20000 && ["delivery","intent","unit_retry"].contains(table) { collect() }
    guard get(table,id) != nil || all(table).count < 20000 else { try ccError("CapacityWait") }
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
    if record && get("evaluation_event", event) != nil { return }
    if record { try put("evaluation_event", event, ["id":event]) }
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
    result(c.s("health"), false, ["health":c.s("health"), "ledgerEpoch":c.s("ledgerEpoch"), "processEpoch":processEpoch, "processIncarnation":processEpoch, "engineId":e, "boundDbUuid":c["boundDbUuid"] ?? NSNull(), "resetState":c.s("resetState"), "needsEvaluation":c.n("evaluationReqSeq") > c.n("evaluationDoneSeq"), "evaluationReqSeq":c.n("evaluationReqSeq"), "evaluationDueMs":c["evaluationDueMs"] ?? NSNull(), "capacityWait":pressure, "lastRecovery":c["lastRecovery"] ?? NSNull(), "pendingEffects":all("delivery").filter { ["Pending", "Applying"].contains($0.s("state")) }.count, "barrier":try barrier() as Any? ?? NSNull()])
  }
  private func backoff(_ n: Int64) -> Int64 { min(30000 << max(0,min(n-1,5)),900000) }
  private func retire() {
    if let old = get("intent",c.s("currentIntent")) {
      old["state"] = "Obsolete"
      for d in all("delivery") where d.s("intentId") == old.s("id") && ["Pending","Applying","Applied"].contains(d.s("state")) { d["state"] = "Retired" }
    }
  }
  private func scheduleEvaluation() throws {
    if pressure || c.s("health") != "Ready" || c.s("resetState") != "Ready" || c["activeDriver"] != nil || c["evaluationDueMs"] == nil { return }
    if try stopped() { return }
    if let old = get("intent",c.s("currentIntent")), old.s("state") == "Current", old.s("semantic") != "None", old.n("absDueMs") <= c.n("evaluationDueMs") { return }
    _ = try plan("At",due:c["evaluationDueMs"],sample:wall(),constraints:["batteryNotLow":false],db:c.s("boundDbUuid"))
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
  func call(_ m: String, _ a: Row, engine e: String) throws -> Row {
    try Self.validate(m,a)
    guard !fault && ownerValid() && elapsed() >= 0 else { fault = true; try ccError("Fault") }
    let backup = try JSONSerialization.data(withJSONObject:state)
    do {
      try expire()
      let r: Row
      if ["status", "processIncarnation"].contains(m) { r = try snapshot(e) }
      else {
        if m != "beginBootstrap", a.s("ledgerEpoch") != c.s("ledgerEpoch") || a.s("processEpoch") != processEpoch { try ccError("Stale") }
        let hash = try ccDigest(m+"|"+e+"|"+ccCanonical(a)), req = a.s("requestId")
        if let receipt = get("operation_receipt", req) {
          guard receipt.s("digest") == hash, let prior = receipt.row("result") else { try ccError("Invalid") }
          r = prior.mutableCopy() as! Row; r["grant"] = false; r["replayed"] = true
        } else {
          r = try executeWithCapacity(m,a,e)
          if m != "unitRetry" && !pressure { try put("operation_receipt",req,["id":req,"digest":hash,"result":try ccCopy(r),"processEpoch":processEpoch,"engineId":e]); maintenanceTicks = (maintenanceTicks+1)%32; if maintenanceTicks == 0 { collect() } }
        }
      }
      let reply = try ccCopy(r) // No live row may cross the asynchronous main-queue reply boundary.
      try persist(state); return reply
    } catch {
      state = try JSONSerialization.jsonObject(with:backup,options:.mutableContainers) as! Row
      if case CampaignFailure.code(let code) = error, code != "Fault" { throw error }
      fault = true; throw error
    }
  }
  private let cleanup: Set<String> = ["end","revoke","actualTxnEnd","abandonWrite","closeProtected","releaseStop","releasePlanner","finishDriverWithoutPlan","dbResetComplete","bootstrapDbVerified","bootstrapActualEnd"]
  private func executeWithCapacity(_ m: String, _ a: Row, _ e: String) throws -> Row {
    // Android returns this read before receipts and capacity admission.
    if m == "unitRetry" { return try execute(m,a,e) }
    if pressure || all("operation_receipt").count >= 20000 {
      pressure = true
      if m == "enterUnit" {
        let p = try own("participant",a.s("handle"),e)
        if p.s("state") == "Reserved" { try revoke(p) }; return result("Stopped",false,["capacityWait":true])
      }
      if ["enterWrite","enterProtected"].contains(m) {
        let p = try own("permit",a.s("permitId"),e)
        guard (p.s("kind") == "business_write") == (m == "enterWrite") else { try ccError("Invalid") }
        if p.s("state") == "Granted" { try close(p) }; return result(p.s("state") == "InUse" ? "AlreadyEntered" : "Closed",false,["capacityWait":true])
      }
      if m == "finishDriverWithPlan" {
        let alt = a.mutableCopy() as! Row; alt["outcome"] = "yield"
        let r = try execute("finishDriverWithoutPlan",alt,e)
        return r.s("code") == "Ended" ? result("ScheduleWait",false,["ended":true,"capacityWait":true]) : r
      }
      guard cleanup.contains(m) else { try ccError("CapacityWait") }
      let r = try execute(m,a,e); r["capacityWait"] = true; return r
    }
    return try execute(m,a,e)
  }
  private func collect() {
    for d in all("delivery") where ["Finished","Retired"].contains(d.s("state")) && d.n("seq") < c.n("nextSeq") { state.row("delivery")?.removeObject(forKey:d.s("id")) }
    let live = Set(all("delivery").map { $0.s("intentId") })
    for i in all("intent") where i.s("id") != c.s("currentIntent") && i.s("state") == "Obsolete" && !live.contains(i.s("id")) { state.row("intent")?.removeObject(forKey:i.s("id")) }
    for r in all("unit_retry") where r.n("noProgressCount") == 0 && (r["retryAtMs"] == nil || r["retryAtMs"] is NSNull) { state.row("unit_retry")?.removeObject(forKey:r.s("id")) }
  }
  static func validateSaved(_ state: Row) throws {
    guard let c = state.row("control"), c.n("schemaVersion") == 1,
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
    for table in ["participant","permit","barrier","intent","delivery","operation_receipt","unit_retry","evaluation_event"] {
      guard state[table] == nil || state.row(table) != nil else { try ccError("Fault") }
      for value in state.row(table)?.allValues ?? [] {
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
      if c.s("health") != "Recovering" {
        if let previous = c.row("bootstrapVerified"), previous.s("engineId") == e, previous.s("requestId") == a.s("requestId"), previous.s("capability") == a.s("capability"), previous.s("dbUuid") == a.s("dbUuid") {
          let r = try snapshot(e); r["replayed"] = true; return r
        }
        try ccError("InvalidTransition")
      }
      guard let b = c.row("bootstrap"), b.s("engineId") == e, b.s("id") == a.s("capability") else { try ccError("Foreign") }
      if c.s("resetState") != "Ready", c["resetTargetUuid"] != nil, c.s("resetTargetUuid") != a.s("dbUuid") { try ccError("StorageWait") }
      c["bootstrapVerified"] = Row(dictionary:["engineId":e,"requestId":a.s("requestId"),"capability":a.s("capability"),"dbUuid":a.s("dbUuid")])
      c["boundDbUuid"] = a.s("dbUuid"); c["resetState"] = "Ready"; c["health"] = "Ready"; c.removeObjects(forKeys:["bootstrap","resetTargetUuid"]); return try snapshot(e)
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
      let parent = try own("participant",a.s("parentHandle"),e)
      guard parent.s("unit") == "driver", parent.s("state") == "Running", parent.s("dbUuid") == a.s("dbUuid") else { try ccError("InvalidTransition") }
      let p = try reserve(e,a.s("dbUuid"),a.s("unit"),parent.s("id"),a.b("covered")); return result("Reserved",false,["handle":p.s("id")])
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
      try bump("barrierGeneration"); let id = ccUUID(), gen = c.n("barrierGeneration"), deadline = elapsed()+a.n("ttlMs")
      try put("barrier",id,["id":id,"engineId":e,"processEpoch":processEpoch,"ownerId":a.s("ownerId"),"generation":gen,"state":"Held","deadlineElapsedMs":deadline])
      for p in all("participant") { try revoke(p) }; return result("Held",false,["barrierId":id,"generation":gen,"deadlineElapsedMs":deadline])
    case "renewStop":
      let b = try barrierOwned(a,e,held:false)
      if b.s("state") != "Held" { return result("Lost") }; b["deadlineElapsedMs"] = elapsed()+a.n("ttlMs"); return result("Held",false,["deadlineElapsedMs":b.n("deadlineElapsedMs")])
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
      try bound(a); try evaluation(a.s("eventId")); try scheduleEvaluation(); return result("Ready",false,["evaluationReqSeq":c.n("evaluationReqSeq"),"evaluationDueMs":c["evaluationDueMs"] ?? NSNull()])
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
      r["code"] = "Ready"; r["grant"] = false; return r
    case "recordUnitOutcome":
      let p = try own("participant",a.s("handle"),e)
      guard Self.units.contains(p.s("unit")), p.s("state") == "Ended", p.s("endReason") == "actual_end" else { try ccError("InvalidTransition") }
      guard p.s("dbUuid") == c.s("boundDbUuid") else { try ccError("Stale") }
      let parent = try own("participant",p.s("parentHandle"),e)
      guard try !stopped(), parent.s("unit") == "driver", parent.s("state") == "Running", parent.s("dbUuid") == p.s("dbUuid"), c.s("activeDriver") == parent.s("id") else { try ccError("InvalidTransition") }
      let key = ccDigest(p.s("dbUuid")+"|"+p.s("unit")+"|"+a.s("workIdentity")), oid = "outcome:"+a.s("outcomeId"), kind = a.s("outcome")
      let signature = ccDigest(p.s("id")+"|"+key+"|"+kind+"|"+String(a.n("nowMs")))
      if let prior = get("evaluation_event",oid) {
        guard prior.s("digest") == signature, let row = prior.row("result") else { try ccError("Invalid") }
        let r = row.mutableCopy() as! Row; r["code"] = "Ready"; r["grant"] = false; return r
      }
      let old = get("unit_retry",key), oldN = old?.n("noProgressCount") ?? 0
      let n = kind == "NoProgress" ? min(oldN+1,6) : ["Progress","Yield"].contains(kind) ? 0 : oldN
      let oldAt = old?["retryAtMs"] as? NSNumber
      var at: Int64? = oldAt?.int64Value
      if kind == "Progress" { at = nil }
      if ["Yield","NoProgress"].contains(kind) {
        let delay: Int64 = kind == "Yield" ? 30000 : backoff(n)
        guard a.n("nowMs") <= Int64.max-delay else { try ccError("Invalid") }
        at = kind == "Yield" ? a.n("nowMs")+delay : max(oldAt?.int64Value ?? 0,a.n("nowMs")+delay)
      }
      let row: Row = ["id":key,"dbUuid":p.s("dbUuid"),"noProgressCount":n,"retryAtMs":at as Any? ?? NSNull()]
      if n == 0 && at == nil { state.row("unit_retry")?.removeObject(forKey:key) } else { try put("unit_retry",key,row) }
      try put("evaluation_event",oid,["id":a.s("outcomeId"),"digest":signature,"result":row.mutableCopy()])
      let r = row.mutableCopy() as! Row; r["code"] = "Ready"; r["grant"] = false; return r
    case "repairPendingDeliveries":
      let tickets = all("delivery").filter { ["Pending","Applying","Applied"].contains($0.s("state")) }.prefix(Int(a.n("limit"))).map { $0.s("id") }
      return result(tickets.isEmpty ? "Ready" : "ScheduleWait",false,["tickets":tickets,"effects":tickets.map { _ in "ScheduleWait" },"unsupportedReason":"이 기기에서는 앱을 닫은 뒤 자동 실행을 아직 지원하지 않아요."])
    default: try ccError("Unsupported")
    }
  }
}
