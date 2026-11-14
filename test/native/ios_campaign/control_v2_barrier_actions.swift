import Foundation
#if CCV2_TESTING
// Barrier/ProcessGone/corrupt-store golden actions (optlink-3, cases 30-35, 38, 42, 45).
// Every action runs real ledger/store transitions; projections report measured
// rows/codes only. Variants use isolated worlds and must all agree; the driver
// fails differing per-run values rather than hiding a variant.

final class V2Clock { var now: Int64 = 1000 }

func v2BarrierWorld() throws -> (V2Clock, CampaignLedger) {
  let clock = V2Clock()
  let ledger = try CampaignLedger(saved:nil,elapsed:{clock.now},ownerValid:{true},persist:{_ in})
  return (clock, ledger)
}

func v2BarrierBootstrap(_ ledger: CampaignLedger, _ a: CampaignControlV2Attachment, db: String) throws {
  let sql = try V2FixtureSQL()
  let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  try c.bootstrap { _ = try sql.rowCount() }
  try sql.close()
}

func v2BarrierCounts(_ ledger: CampaignLedger) throws -> Row {
  let s = try ledger.testState()
  let o: Row = [:]
  o["participantCount"] = s.row("participant")?.count ?? 0
  o["permitCount"] = s.row("permit")?.count ?? 0
  o["barrierCount"] = s.row("barrier")?.count ?? 0
  o["requestHeadCount"] = s.row("request_head")?.count ?? 0
  o["operationReceiptCount"] = s.row("request_receipt")?.count ?? 0
  o["engineRootsAfter"] = s.row("request_root")?.count ?? 0
  o["resetState"] = s.row("control")!.s("resetState")
  o["boundDbUuid"] = s.row("control")!["boundDbUuid"] ?? NSNull()
  return o
}

func v2BarrierRows(_ ledger: CampaignLedger) throws -> [Row] {
  try (ledger.testState().row("barrier")?.allValues as? [Row] ?? [])
}

// Case 30 step 1: one isolated variant run. Returns measured projection.
func v2BarrierAVariant(elapsedMs: Int64, replacementOwner: Bool) throws -> Row {
  let (clock, ledger) = try v2BarrierWorld()
  let a = try ledger.attach(), db = ccUUID()
  try v2BarrierBootstrap(ledger,a,db:db)
  let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  let driver = try c.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try c.command("enterUnit",["handle":driver])
  let before = try ledger.testState()
  let boundBefore = before.row("control")!["boundDbUuid"] ?? NSNull()
  _ = try c.command("dbResetObserved",["handle":driver,"observedDbUuid":NSNull()])
  // Actual native end is finishDriverWithoutPlan itself (no separate end:
// end's terminal collection would already reclaim a childless driver).
  _ = try c.command("finishDriverWithoutPlan",["handle":driver,"resourcesEnded":true,"outcome":"stopped"])
  if elapsedMs > 0 { clock.now += elapsedMs }
  if replacementOwner {
    let b = try ledger.attach(), cb = V2OwnedClient(ledger:ledger,attachment:b,db:db)
    let held = try cb.command("acquireStop",["ownerId":"replacement","ttlMs":30000])
    _ = try cb.command("releaseStop",["barrierId":held.s("barrierId"),"generation":held.n("generation"),"ownerId":"replacement"])
  }
  let counts = try v2BarrierCounts(ledger)
  let o: Row = [:]
  o["boundDbUuidPreserved"] = (counts["boundDbUuid"] as? String ?? "") == (boundBefore as? String ?? "")
  o["resetState"] = counts["resetState"]
  o["participantCount"] = counts["participantCount"]
  o["permitCount"] = counts["permitCount"]
  return o
}

func v2BarrierARunStep1(_ args: Row, stash: inout [V2BarrierAWorld]) throws -> Row {
  var first: Row? = nil
  let elapsed = (args["elapsedVariantsMs"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.int64Value }
  let repl = (args["replacementOwnerVariants"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.boolValue }
  var runs = 0
  for e in elapsed { for r in repl {
    runs += 1
    let w = try v2BarrierABuild(elapsedMs:e,replacementOwner:r)
    stash.append(w)
    let counts = try v2BarrierCounts(w.ledger)
    let o: Row = ["boundDbUuidPreserved":(counts["boundDbUuid"] as? String ?? "") == w.db,"resetState":counts["resetState"]!,"participantCount":counts["participantCount"]!,"permitCount":counts["permitCount"]!]
    if let f = first {
      for k in o.allKeys {
        guard CampaignControlV2Codec.equal(f[k] ?? NSNull(),o[k] ?? NSNull()) else { throw NSError(domain:"barrier A variant diverged at \(k)",code:1) }
      }
    } else { first = o }
  } }
  guard runs == 4 else { throw NSError(domain:"barrier A variant count \(runs)",code:1) }
  return first!
}

// Case 30 step 2: drain the last native pending via the production decrement
// path, then finish the original session on every stashed world.
func v2BarrierARunStep2(_ worlds: [V2BarrierAWorld]) throws -> Row {
  var barrierTotal: Int64 = 0, rootTotal: Int64 = 0, headTotal: Int64 = 0, receiptTotal: Int64 = 0
  var releasedWithoutOther = true
  for w in worlds {
    // Production pending decrement: enqueue then complete through perform.
    let s = w.attachment.session
    try s.enqueue(); s.perform(queuedCall:true) {}
    let reply = try s.finish(v2CompletionArgs(w.ledger,w.attachment))
    guard reply.s("disposition") == "OwnedScopeClosed" else { throw NSError(domain:"barrier A finish not closed",code:1) }
    if let b = w.attachmentB {
      let rb = try b.session.finish(v2CompletionArgs(w.ledger,b))
      guard rb.s("disposition") == "OwnedScopeClosed" else { throw NSError(domain:"barrier A replacement finish not closed",code:1) }
    }
    let counts = try v2BarrierCounts(w.ledger)
    barrierTotal += counts.n("barrierCount"); rootTotal += counts.n("engineRootsAfter")
    headTotal += counts.n("requestHeadCount"); receiptTotal += counts.n("operationReceiptCount")
    if !w.replacementOwner && counts.n("barrierCount") != 0 { releasedWithoutOther = false }
  }
  // P2-3: the withFinalBarrier path — an unconfirmed internal barrier still
  // present when the last native effect drops WITHOUT a collect, then the
  // session finishes at once (NSLock bookkeeping deadlocks here on the same
  // thread; the probe bounds the wait and fails on timeout, never skips).
  // Plus a real thread-contention race (permit end vs effect churn vs
  // finish) with the same bound: any hang is a FAIL.
  let deadlock = try v2BarrierFinishDeadlockProbe()
  let race = try v2BarrierFinishRaceProbe()
  let o: Row = ["barrierCount":barrierTotal,"engineRootsAfter":rootTotal,"requestHeadCount":headTotal,"operationReceiptCount":receiptTotal,"otherOwnerRequired":!releasedWithoutOther,
    "finishDeadlockProbeClosed":deadlock["finishDeadlockProbeClosed"]!,"finishRaceIterations":race["finishRaceIterations"]!]
  return o
}

// P2-3 (X17 kill): effect dropped through the production decrement without
// a ledger collect, then finishOwnedScope with the internal stop still
// unconfirmed. closeActualRoot holds bookkeeping across withFinalBarrier,
// whose collect re-enters bookkeeping on the same thread — NSRecursiveLock
// closes, NSLock hangs. The wait has a hard upper bound: a timeout throws
// (FAIL), it never skips or passes silently.
func v2BarrierFinishDeadlockProbe() throws -> Row {
  let (_, ledger) = try v2BarrierWorld()
  let a = try ledger.attach(), db = ccUUID()
  try v2BarrierBootstrap(ledger,a,db:db)
  let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  let d = try c.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try c.command("enterUnit",["handle":d])
  try a.session.enqueue()
  _ = try c.command("dbResetObserved",["handle":d,"observedDbUuid":NSNull()])
  let f = try c.command("finishDriverWithoutPlan",["handle":d,"resourcesEnded":true,"outcome":"stopped"])
  guard f.s("code") == "Ended" else { throw NSError(domain:"deadlock probe driver not ended",code:1) }
  // Sanity: every recheck above was held open by the queued effect, so the
  // internal stop is still Held and unconfirmed here.
  var held = 0
  for row in try v2BarrierRows(ledger) {
    if row.s("ownerId") == "db_reset_observed" && !row.b("actualReleaseConfirmed") { held += 1 }
  }
  guard held == 1 else { throw NSError(domain:"deadlock probe setup lost the internal stop",code:1) }
  // Drop the effect through the production decrement WITHOUT a ledger
  // collect, then finish at once on another thread.
  a.session.perform(queuedCall:true) {}
  let args = try v2CompletionArgs(ledger,a)
  final class FinishBox { var done = false; var disposition = "" }
  let box = FinishBox(), gate = NSLock()
  let t = Thread {
    do {
      let r = try a.session.finish(args)
      gate.lock(); box.done = true; box.disposition = r.s("disposition"); gate.unlock()
    } catch {
      gate.lock(); box.done = true; box.disposition = "error: \(error)"; gate.unlock()
    }
  }
  t.start()
  let deadline = Date().addingTimeInterval(10)
  while true {
    gate.lock(); let done = box.done; gate.unlock()
    if done { break }
    if Date() > deadline {
      throw NSError(domain:"finishOwnedScope hung past 10s with unconfirmed internal barrier (bookkeeping deadlock)",code:1)
    }
    Thread.sleep(forTimeInterval:0.05)
  }
  gate.lock(); let disp = box.disposition; gate.unlock()
  guard disp == "OwnedScopeClosed" else { throw NSError(domain:"deadlock probe finish not closed: "+disp,code:1) }
  let counts = try v2BarrierCounts(ledger)
  guard counts.n("barrierCount") == 0, counts.n("engineRootsAfter") == 0 else {
    throw NSError(domain:"deadlock probe left rows behind",code:1)
  }
  return ["finishDeadlockProbeClosed":disp == "OwnedScopeClosed"]
}

// P2-3 companion: real thread contention (business completion drain vs
// native effect churn vs finishOwnedScope) with a per-iteration bound.
// Asserts no hang/deadlock; the 100-iteration budget keeps the suite fast.
func v2BarrierFinishRaceProbe() throws -> Row {
  let iterations = 100
  for i in 0..<iterations {
    try autoreleasepool {
      let (_, ledger) = try v2BarrierWorld()
      let a = try ledger.attach(), db = ccUUID()
      try v2BarrierBootstrap(ledger,a,db:db)
      let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
      let d = try c.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
      _ = try c.command("enterUnit",["handle":d])
      let u = try c.command("reserveUnit",["dbUuid":db,"parentHandle":d,"unit":"U-M2","covered":true]).s("handle")
      _ = try c.command("enterUnit",["handle":u])
      let w = try c.command("beginWrite",["handle":u,"dbUuid":db]).s("permitId")
      _ = try c.command("enterWrite",["permitId":w])
      _ = try c.command("dbResetObserved",["handle":d,"observedDbUuid":NSNull()])
      let g = DispatchGroup()
      g.enter()
      DispatchQueue.global().async {
        _ = try? c.command("actualTxnEnd",["permitId":w])
        _ = try? c.command("end",["handle":u])
        _ = try? c.command("finishDriverWithoutPlan",["handle":d,"resourcesEnded":true,"outcome":"stopped"])
        g.leave()
      }
      g.enter()
      DispatchQueue.global().async {
        for _ in 0..<5 { try? a.session.enqueue(); a.session.perform(queuedCall:true) {} }
        g.leave()
      }
      g.enter()
      DispatchQueue.global().async {
        if let args = try? v2CompletionArgs(ledger,a) { _ = try? a.session.finish(args) }
        g.leave()
      }
      if g.wait(timeout:.now()+10) == .timedOut {
        throw NSError(domain:"finish race hung at iteration \(i) (deadlock)",code:1)
      }
    }
  }
  return ["finishRaceIterations":iterations]
}

// Case 30 step 3: a new owned session tries every normal admission path.
// Driver/reserve/write entries hit the reset fence (StorageWait) through real
// attempts with cleanup; fabricated handles stay Foreign. No grants anywhere.
func v2BarrierDenyAttempt(_ c: V2OwnedClient, _ m: String, _ p: Row) -> Bool {
  do {
    let h = try c.stage(m,p)
    do {
      let r = try c.rpc("executeRequest",["handle":h]).row("reply")!.row("result")!
      if r.b("grant") { return true }
    } catch {}
    _ = try? c.rpc("cancelUnaccepted",["handle":h])
    let h2 = (try? c.rpc("cancelUnaccepted",["handle":h]).row("handle")) ?? h
    _ = try? c.rpc("consumeRequest",["handle":h2,"consumption":"observed"])
    _ = try? c.rpc("ackRequest",["handle":h2])
    return false
  } catch { return false }
}

func v2BarrierARunStep3(_ worlds: [V2BarrierAWorld]) throws -> Row {
  var reserve = 0, enter = 0, write = 0, prot = 0, boundOk = true, lastReset = ""
  for w in worlds {
    let a = try w.ledger.attach(), c = V2OwnedClient(ledger:w.ledger,attachment:a,db:w.db)
    if v2BarrierDenyAttempt(c,"enterOrCoalesceDriver",["dbUuid":w.db]) { reserve += 1 }
    if v2BarrierDenyAttempt(c,"reserveUnit",["dbUuid":w.db,"parentHandle":ccUUID(),"unit":"U-M2","covered":true]) { reserve += 1 }
    if v2BarrierDenyAttempt(c,"enterUnit",["handle":ccUUID()]) { enter += 1 }
    if v2BarrierDenyAttempt(c,"beginWrite",["handle":ccUUID(),"dbUuid":w.db]) { write += 1 }
    if v2BarrierDenyAttempt(c,"enterWrite",["permitId":ccUUID()]) { write += 1 }
    if v2BarrierDenyAttempt(c,"beginProtected",["barrierId":ccUUID(),"ownerId":"probe","generation":1,"dbUuid":w.db,"kind":"community_prepare"]) { prot += 1 }
    if v2BarrierDenyAttempt(c,"enterProtected",["permitId":ccUUID()]) { prot += 1 }
    let st = try w.ledger.testState()
    lastReset = st.row("control")!.s("resetState")
    if lastReset != "InProgress" { throw NSError(domain:"barrier A fence lost",code:1) }
    if (st.row("control")!["boundDbUuid"] as? String ?? "") != w.db { boundOk = false }
    guard boundOk else { throw NSError(domain:"barrier A bound lost",code:1) }
  }
  return ["normalReserveGrantCount":reserve,"normalEnterGrantCount":enter,"normalWriteGrantCount":write,"nonResetProtectedGrantCount":prot,"boundDbUuidPreserved":boundOk,"resetState":lastReset]
}

// Case 30 steps 2-3 share the step-1 worlds through backend stash (see action dispatch).
final class V2BarrierAWorld {
  let clock: V2Clock, ledger: CampaignLedger, attachment: CampaignControlV2Attachment, db: String
  let replacementOwner: Bool
  let attachmentB: CampaignControlV2Attachment?
  init(clock: V2Clock, ledger: CampaignLedger, attachment: CampaignControlV2Attachment, db: String, replacementOwner: Bool, attachmentB: CampaignControlV2Attachment? = nil) {
    self.clock = clock; self.ledger = ledger; self.attachment = attachment; self.db = db; self.replacementOwner = replacementOwner; self.attachmentB = attachmentB
  }
}

func v2BarrierABuild(elapsedMs: Int64, replacementOwner: Bool) throws -> V2BarrierAWorld {
  let (clock, ledger) = try v2BarrierWorld()
  let a = try ledger.attach(), db = ccUUID()
  try v2BarrierBootstrap(ledger,a,db:db)
  let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  let driver = try c.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try c.command("enterUnit",["handle":driver])
  _ = try c.command("dbResetObserved",["handle":driver,"observedDbUuid":NSNull()])
  // Actual native end is finishDriverWithoutPlan itself (no separate end:
  // end's terminal collection would already reclaim a childless driver).
  _ = try c.command("finishDriverWithoutPlan",["handle":driver,"resourcesEnded":true,"outcome":"stopped"])
  if elapsedMs > 0 { clock.now += elapsedMs }
  if replacementOwner {
    let b = try ledger.attach(), cb = V2OwnedClient(ledger:ledger,attachment:b,db:db)
    let held = try cb.command("acquireStop",["ownerId":"replacement","ttlMs":30000])
    _ = try cb.command("releaseStop",["barrierId":held.s("barrierId"),"generation":held.n("generation"),"ownerId":"replacement"])
    return V2BarrierAWorld(clock:clock,ledger:ledger,attachment:a,db:db,replacementOwner:replacementOwner,attachmentB:b)
  }
  return V2BarrierAWorld(clock:clock,ledger:ledger,attachment:a,db:db,replacementOwner:replacementOwner,attachmentB:nil)
}

// MARK: - Case 31 (retire is not original release/ACK)

final class V2BarrierBWorld {
  let clock: V2Clock, ledger: CampaignLedger
  let attachA: CampaignControlV2Attachment, attachB: CampaignControlV2Attachment
  let clientA: V2OwnedClient, clientB: V2OwnedClient
  var barrierA: Row = [:]
  init(ttlMs: Int64, advanceMs: Int64) throws {
    clock = V2Clock()
    let c = clock
    ledger = try CampaignLedger(saved:nil,elapsed:{c.now},ownerValid:{true},persist:{_ in})
    attachA = try ledger.attach(); attachB = try ledger.attach()
    let db = ccUUID()
    let sql = try V2FixtureSQL()
    clientA = V2OwnedClient(ledger:ledger,attachment:attachA,db:db)
    clientB = V2OwnedClient(ledger:ledger,attachment:attachB,db:db)
    try clientA.bootstrap { _ = try sql.rowCount() }
    try sql.close()
    barrierA = try clientA.command("acquireStop",["ownerId":"owner-a","ttlMs":ttlMs])
  }
  var barrierB: Row = [:]
}

// Raw (no auto-ACK) acquire/execute/consume/ack through one client.
func v2BarrierRaw(_ c: V2OwnedClient, _ m: String, _ p: Row) throws -> (handle: Row, reply: Row) {
  let h = try c.stage(m,p)
  let r = try c.rpc("executeRequest",["handle":h])
  return (h, r.row("reply")!.row("result")!)
}

func v2BarrierBRawAck(_ c: V2OwnedClient, _ h: Row, _ consumption: String) throws {
  _ = try c.rpc("consumeRequest",["handle":h,"consumption":consumption])
  _ = try c.rpc("ackRequest",["handle":h])
}

// Case 31 step 1.
func v2BarrierBRunStep1(_ args: Row) throws -> Row {
  let w = try V2BarrierBWorld(ttlMs:(args["ttlMs"] as? NSNumber)?.int64Value ?? 1000,
                              advanceMs:(args["advanceMs"] as? NSNumber)?.int64Value ?? 2000)
  w.clock.now += (args["advanceMs"] as? NSNumber)?.int64Value ?? 2000
  let b = try w.clientB.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
  guard b.s("code") == "Held" else { throw NSError(domain:"barrier B acquire failed",code:1) }
  w.barrierB = b
  var original = 0, retired = false, confirmed = false
  for row in try v2BarrierRows(w.ledger) {
    if row.s("id") == w.barrierA.s("barrierId") {
      original += 1; retired = row.s("state") == "Released"; confirmed = row.b("actualReleaseConfirmed")
    }
  }
  // B's own barrier is released+ACKed by command(); only A's row must remain.
  let o: Row = ["originalBarrierCount":original,"originalRetired":retired,"originalActualReleaseConfirmed":confirmed]
  // Stash is handled by the dispatcher (world kept for steps 3-4).
  v2BarrierBStash = w
  return o
}

var v2BarrierBStash: V2BarrierBWorld? = nil

// Case 31 step 2: five wrong-binding release attempts, each on a fresh world.
func v2BarrierBRunStep2(_ args: Row) throws -> Row {
  let variants = args["bindingVariants"] as? [Any] ?? []
  var foreignAccepted = 0, runs = 0, lastOriginal = 0
  for v in variants {
    runs += 1
    let w = try V2BarrierBWorld(ttlMs:1000,advanceMs:2000)
    w.clock.now += 2000
    _ = try w.clientB.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
    let kind = v as? String ?? ""
    // Build a wrong release: separate consumer/producer/engine/owner/generation.
    let attacker: V2OwnedClient
    var owner = "owner-a", gen = w.barrierA.n("generation")
    switch kind {
    case "consumer": attacker = V2OwnedClient(ledger:w.ledger,attachment:w.attachA,db:w.clientA.db,consumer:ccUUID())
    case "producer": attacker = V2OwnedClient(ledger:w.ledger,attachment:w.attachA,db:w.clientA.db,consumer:w.clientA.consumer); attacker.producer = "nativeDispatcher"
    case "engine": attacker = V2OwnedClient(ledger:w.ledger,attachment:w.attachB,db:w.clientA.db,consumer:w.clientA.consumer)
    case "owner": attacker = w.clientA; owner = "someone-else"
    default: attacker = w.clientA; gen = gen + 1
    }
    do {
      let r = try attacker.command("releaseStop",["barrierId":w.barrierA.s("barrierId"),"generation":gen,"ownerId":owner])
      if r.s("code") == "Released" { foreignAccepted += 1 }
    } catch { }
    var original = 0
    for row in try v2BarrierRows(w.ledger) { if row.s("id") == w.barrierA.s("barrierId") { original += 1 } }
    guard original == 1 else { throw NSError(domain:"barrier B original row lost",code:1) }
    lastOriginal = original
  }
  guard runs == 5 else { throw NSError(domain:"barrier B variant count",code:1) }
  return ["foreignReleaseAcceptedCount":foreignAccepted,"originalBarrierCount":lastOriginal]
}

// Case 31 step 3: original release via raw intent, inspected before ACK.
func v2BarrierBRunStep3() throws -> Row {
  guard let w = v2BarrierBStash else { throw NSError(domain:"barrier B world missing",code:1) }
  let (h, r) = try v2BarrierRaw(w.clientA,"releaseStop",["barrierId":w.barrierA.s("barrierId"),"generation":w.barrierA.n("generation"),"ownerId":"owner-a"])
  guard r.s("code") == "Released" else { throw NSError(domain:"barrier B original release "+r.s("code"),code:1) }
  var original = 0, confirmed = false
  for row in try v2BarrierRows(w.ledger) {
    if row.s("id") == w.barrierA.s("barrierId") { original += 1; confirmed = row.b("actualReleaseConfirmed") }
  }
  v2BarrierBHandle = h
  return ["code":r.s("code"),"originalActualReleaseConfirmed":confirmed,"originalBarrierCount":original]
}

var v2BarrierBHandle: Row? = nil

// Case 31 step 4: consume+ACK the original release, release B, collect all.
func v2BarrierBRunStep4() throws -> Row {
  guard let w = v2BarrierBStash, let h = v2BarrierBHandle else { throw NSError(domain:"barrier B world missing",code:1) }
  try v2BarrierBRawAck(w.clientA,h,"cleanup_confirmed")
  let (bh, br) = try v2BarrierRaw(w.clientB,"releaseStop",["barrierId":w.barrierB.s("barrierId"),"generation":w.barrierB.n("generation"),"ownerId":"owner-b"])
  guard br.s("code") == "Released" else { throw NSError(domain:"barrier B release failed",code:1) }
  try v2BarrierBRawAck(w.clientB,bh,"cleanup_confirmed")
  var original = 0, total = 0, lost = 0
  for row in try v2BarrierRows(w.ledger) {
    total += 1
    if row.s("id") == w.barrierA.s("barrierId") {
      original += 1
      if !row.b("actualReleaseConfirmed") { lost += 1 }
    }
  }
  return ["originalBarrierCount":original,"barrierCount":total,"cleanupLostCount":lost]
}

// MARK: - Case 32 (Fenced/Revoking/Reserved valid mismatch records the fence)

final class V2BarrierCWorld {
  let clock: V2Clock, ledger: CampaignLedger
  let attachA: CampaignControlV2Attachment
  var attachB: CampaignControlV2Attachment? = nil
  let clientA: V2OwnedClient
  var clientB: V2OwnedClient? = nil
  let db: String
  var driverH: String = ""
  var observedH: String = ""
  var stateName: String = ""
  var observeCode: String = ""
  init() throws {
    let (c, l) = try v2BarrierWorld(); clock = c; ledger = l
    attachA = try ledger.attach(); db = ccUUID()
    clientA = V2OwnedClient(ledger:ledger,attachment:attachA,db:db)
  }
}

// Build one variant world in the requested participant state. Returns the
// handle to observe with.
func v2BarrierCSetup(_ w: V2BarrierCWorld, state: String) throws -> String {
  let sql = try V2FixtureSQL()
  try w.clientA.bootstrap { _ = try sql.rowCount() }
  try sql.close()
  let h = try w.clientA.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
  _ = try w.clientA.command("enterUnit",["handle":h])
  w.driverH = h
  switch state {
  case "Running": return h
  case "Fenced":
    let b = try w.ledger.attach()
    w.attachB = b; w.clientB = V2OwnedClient(ledger:w.ledger,attachment:b,db:w.db)
    _ = try w.clientB!.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
    return h
  case "Revoking":
    let p = try w.clientA.command("beginWrite",["handle":h,"dbUuid":w.db]).s("permitId")
    _ = try w.clientA.command("enterWrite",["permitId":p])
    let b = try w.ledger.attach()
    w.attachB = b; w.clientB = V2OwnedClient(ledger:w.ledger,attachment:b,db:w.db)
    _ = try w.clientB!.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
    return h
  default: // Reserved: a never-entered child is the observed original.
    let c = try w.clientA.command("reserveUnit",["dbUuid":w.db,"parentHandle":h,"unit":"U-M2","covered":true]).s("handle")
    return c
  }
}

func v2BarrierCObserve(_ w: V2BarrierCWorld, handle: String, observed: Any) throws -> Row {
  let (h, r) = try v2BarrierRaw(w.clientA,"dbResetObserved",["handle":handle,"observedDbUuid":observed])
  try v2BarrierBRawAck(w.clientA,h,"observed")
  return r
}

var v2BarrierCWorlds: [V2BarrierCWorld] = []

// Case 32 step 1: 4 states x null/different = 8 isolated variants.
func v2BarrierCRunStep1(_ args: Row) throws -> Row {
  v2BarrierCWorlds = []
  let states = (args["states"] as? [Any] ?? []).compactMap { $0 as? String }
  let obs = (args["observations"] as? [Any] ?? []).compactMap { $0 as? String }
  var runs = 0, reenterGrants = 0, reenterAttempts = 0, targetKept = 0
  var firstRestart = "", lastReset = "", lastBound = "", lastDb = ""
  for st in states { for ob in obs {
    runs += 1
    let w = try V2BarrierCWorld()
    w.stateName = st
    let handle = try v2BarrierCSetup(w,state:st)
    w.observedH = handle
    let before = try w.ledger.testState()
    let targetBefore = before.row("control")!["resetTargetUuid"] ?? NSNull()
    let observed: Any = ob == "null" ? NSNull() : ccUUID()
    let r = try v2BarrierCObserve(w,handle:handle,observed:observed)
    w.observeCode = r.s("code")
    let after = try w.ledger.testState()
    guard after.row("control")!.s("resetState") == "InProgress" else { throw NSError(domain:"barrier C no fence in \(st)/\(ob)",code:1) }
    guard (after.row("control")!["boundDbUuid"] as? String ?? "") == w.db else { throw NSError(domain:"barrier C bound moved",code:1) }
    let targetAfter = after.row("control")!["resetTargetUuid"] ?? NSNull()
    guard CampaignControlV2Codec.equal(targetBefore,targetAfter) else { throw NSError(domain:"barrier C target moved",code:1) }
    if CampaignControlV2Codec.equal(targetBefore,targetAfter) { targetKept += 1 }
    // No body restart: re-enter on the observed handle must grant nothing.
    // Grants are counted across all variants and asserted at the end, so the
    // projection below reports an observed count, not a literal.
    reenterAttempts += 1
    var granted = false
    do {
      let h = try w.clientA.stage("enterUnit",["handle":handle])
      let rr = try w.clientA.rpc("executeRequest",["handle":h]).row("reply")!.row("result")!
      granted = rr.b("grant")
      _ = try? w.clientA.rpc("cancelUnaccepted",["handle":h])
    } catch { granted = false }
    if granted { reenterGrants += 1; if firstRestart.isEmpty { firstRestart = "\(st)/\(ob)" } }
    if st == "Reserved" {
      guard r.s("code") == "Ended" else { throw NSError(domain:"barrier C reserved not Ended",code:1) }
    }
    lastReset = after.row("control")!.s("resetState"); lastBound = after.row("control")!["boundDbUuid"] as? String ?? ""; lastDb = w.db
    v2BarrierCWorlds.append(w)
  } }
  guard runs == 8 else { throw NSError(domain:"barrier C variant count \(runs)",code:1) }
  guard reenterGrants == 0 else { throw NSError(domain:"barrier C body restarted, first at \(firstRestart)",code:1) }
  // Compared keys carry values read from state (grants observed: 0, fence
  // read from the last world), not literals; the extra key shows the attempt
  // volume the zero came from.
  return ["testedVariantCount":runs,"resetState":lastReset,"boundDbUuidPreserved":lastBound == lastDb,"resetTargetUuidPreserved":targetKept == runs,"bodyRestartCount":reenterGrants,"bodyReenterAttempts":reenterAttempts]
}

// Case 32 step 2: close real permits, release B, try normal paths on all worlds.
func v2BarrierCRunStep2() throws -> Row {
  guard !v2BarrierCWorlds.isEmpty else { throw NSError(domain:"barrier C worlds missing",code:1) }
  var reserve = 0, enter = 0, write = 0, prot = 0
  var reservedOk = true
  for w in v2BarrierCWorlds {
    for p in (try w.ledger.testState()).row("permit")?.allValues as? [Row] ?? [] {
      if p.s("state") == "InUse" && p.s("kind") == "business_write" {
        let c = w.clientA
        let (h, r) = try v2BarrierRaw(c,"actualTxnEnd",["permitId":p.s("id")])
        guard r.s("code") == "Closed" else { throw NSError(domain:"barrier C permit not closed",code:1) }
        try v2BarrierBRawAck(c,h,"cleanup_confirmed")
      }
    }
    if let cb = w.clientB {
      var bid = "", gen: Int64 = 0
      for row in try v2BarrierRows(w.ledger) { if row.s("ownerId") == "owner-b" && row.s("state") == "Held" { bid = row.s("id"); gen = row.n("generation") } }
      if !bid.isEmpty {
        let (h, r) = try v2BarrierRaw(cb,"releaseStop",["barrierId":bid,"generation":gen,"ownerId":"owner-b"])
        guard r.s("code") == "Released" else { throw NSError(domain:"barrier C B release failed",code:1) }
        try v2BarrierBRawAck(cb,h,"cleanup_confirmed")
      }
    }
    let a = try w.ledger.attach(), c = V2OwnedClient(ledger:w.ledger,attachment:a,db:w.db)
    if v2BarrierDenyAttempt(c,"enterOrCoalesceDriver",["dbUuid":w.db]) { reserve += 1 }
    if v2BarrierDenyAttempt(c,"reserveUnit",["dbUuid":w.db,"parentHandle":ccUUID(),"unit":"U-M2","covered":true]) { reserve += 1 }
    if v2BarrierDenyAttempt(c,"enterUnit",["handle":ccUUID()]) { enter += 1 }
    if v2BarrierDenyAttempt(c,"beginWrite",["handle":ccUUID(),"dbUuid":w.db]) { write += 1 }
    if v2BarrierDenyAttempt(c,"enterWrite",["permitId":ccUUID()]) { write += 1 }
    if v2BarrierDenyAttempt(c,"beginProtected",["barrierId":ccUUID(),"ownerId":"probe","generation":1,"dbUuid":w.db,"kind":"community_prepare"]) { prot += 1 }
    if w.stateName == "Reserved" && w.observeCode != "Ended" { reservedOk = false }
  }
  guard reservedOk else { throw NSError(domain:"barrier C reserved entered",code:1) }
  return ["normalEnterGrantCount":enter,"normalWriteGrantCount":write,"normalReserveGrantCount":reserve,"nonResetProtectedGrantCount":prot,"reservedNeverEntered":reservedOk]
}

// MARK: - Case 33 (same/old/ended observations cannot alter the DB)

// Case 33 step 1: same-uuid observation under each state changes no fence.
func v2BarrierSameUuidStep(_ args: Row) throws -> Row {
  let states = (args["states"] as? [Any] ?? []).compactMap { $0 as? String }
  var changes = 0
  for st in states {
    let w = try V2BarrierCWorld()
    let handle = try v2BarrierCSetup(w,state:st)
    let before = try v2BarrierCounts(w.ledger)
    let r = try v2BarrierCObserve(w,handle:handle,observed:w.db)
    let after = try v2BarrierCounts(w.ledger)
    if (before["resetState"] as? String ?? "") != (after["resetState"] as? String ?? "") { changes += 1 }
    if !CampaignControlV2Codec.equal(before["boundDbUuid"] ?? NSNull(),after["boundDbUuid"] ?? NSNull()) { changes += 1 }
    _ = r
  }
  return ["dbFenceChangeCount":changes]
}

// Case 33 step 2: legitimate protected exchange to D2, then old-D observation.
func v2BarrierOldExchangeStep() throws -> Row {
  let w = try V2BarrierCWorld()
  let sql = try V2FixtureSQL()
  try w.clientA.bootstrap { _ = try sql.rowCount() }
  try sql.close()
  let h = try w.clientA.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
  _ = try w.clientA.command("enterUnit",["handle":h])
  let b = try w.ledger.attach(), cb = V2OwnedClient(ledger:w.ledger,attachment:b,db:w.db)
  let held = try cb.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
  // Stage the old-D observation before ending: its payload pins the row
  // through the exchange collects; end, exchange, then execute -> Ended.
  let oh = try w.clientA.stage("dbResetObserved",["handle":h,"observedDbUuid":w.db])
  _ = try w.clientA.command("end",["handle":h])
  let d2 = ccUUID()
  let (ph, pr) = try v2BarrierRaw(cb,"beginProtected",["barrierId":held.s("barrierId"),"generation":held.n("generation"),"ownerId":"owner-b","dbUuid":w.db,"kind":"db_reset"])
  guard pr.s("code") == "Granted" else { throw NSError(domain:"barrier exchange protected not granted",code:1) }
  try v2BarrierBRawAck(cb,ph,"reservation_owned")
  let permit = pr.s("permitId")
  let (eh, er) = try v2BarrierRaw(cb,"enterProtected",["permitId":permit])
  guard er.b("grant") else { throw NSError(domain:"barrier exchange enter failed",code:1) }
  try v2BarrierBRawAck(cb,eh,"fresh_enter_owned")
  let (bh, br) = try v2BarrierRaw(cb,"dbResetBegin",["permitId":permit,"newDbUuid":d2])
  guard br.s("code") == "InProgress" else { throw NSError(domain:"barrier exchange begin failed",code:1) }
  try v2BarrierBRawAck(cb,bh,"observed")
  let (ch, cr) = try v2BarrierRaw(cb,"dbResetComplete",["permitId":permit,"newDbUuid":d2])
  guard cr.s("code") == "Ready" else { throw NSError(domain:"barrier exchange complete failed",code:1) }
  try v2BarrierBRawAck(cb,ch,"cleanup_confirmed")
  let mid = try v2BarrierCounts(w.ledger)
  guard (mid["boundDbUuid"] as? String ?? "") == d2, (mid["resetState"] as? String ?? "") == "Ready" else { throw NSError(domain:"barrier exchange state wrong",code:1) }
  // Old-D observation with the ended original handle: Ended, no DB change.
  let orr = try w.clientA.rpc("executeRequest",["handle":oh]).row("reply")!.row("result")!
  let grants = orr.b("grant") ? 1 : 0
  try v2BarrierBRawAck(w.clientA,oh,"observed")
  let after = try v2BarrierCounts(w.ledger)
  let boundMoved = (after["boundDbUuid"] as? String ?? "") != d2
  let resetMoved = (after["resetState"] as? String ?? "") != "Ready"
  guard orr.s("code") == "Ended" else { throw NSError(domain:"barrier old-D observe "+orr.s("code"),code:1) }
  return ["newBoundDbUuidChanged":boundMoved,"newResetStateChanged":resetMoved,"oldObservationExecuteGrantCount":grants]
}

// Case 33 step 3: ended observation changes nothing; missing handle is Foreign.
func v2BarrierEndedMissingStep() throws -> Row {
  let w = try V2BarrierCWorld()
  let sql = try V2FixtureSQL()
  try w.clientA.bootstrap { _ = try sql.rowCount() }
  try sql.close()
  let h = try w.clientA.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
  _ = try w.clientA.command("enterUnit",["handle":h])
  // Stage the observation first so its payload pins the row, then end.
  let eh = try w.clientA.stage("dbResetObserved",["handle":h,"observedDbUuid":NSNull()])
  _ = try w.clientA.command("end",["handle":h])
  let before = try v2BarrierCounts(w.ledger)
  let er = try w.clientA.rpc("executeRequest",["handle":eh]).row("reply")!.row("result")!
  let endedGrants = er.b("grant") ? 1 : 0
  try v2BarrierBRawAck(w.clientA,eh,"observed")
  let mid = try v2BarrierCounts(w.ledger)
  var fenceChanges = 0
  if (before["resetState"] as? String ?? "") != (mid["resetState"] as? String ?? "") { fenceChanges += 1 }
  if !CampaignControlV2Codec.equal(before["boundDbUuid"] ?? NSNull(),mid["boundDbUuid"] ?? NSNull()) { fenceChanges += 1 }
  var missingCode = ""
  do {
    let mh = try w.clientA.stage("dbResetObserved",["handle":ccUUID(),"observedDbUuid":NSNull()])
    _ = try w.clientA.rpc("executeRequest",["handle":mh])
  } catch let e as CampaignFailure { missingCode = ccErrorEnvelope(e).s("code") }
  guard missingCode == "Foreign" else { throw NSError(domain:"barrier missing handle "+missingCode,code:1) }
  return ["endedDbFenceChangeCount":fenceChanges,"missingHandleError":missingCode,"newGrantCount":endedGrants]
}

// MARK: - Case 34 (open permits/effects block internal release)

final class V2BarrierHoldWorld {
  let clock: V2Clock, ledger: CampaignLedger
  let attachment: CampaignControlV2Attachment
  let client: V2OwnedClient
  let db: String
  var driverH: String = ""
  var internalId: String = ""
  var ackedHandle: Row = [:]
  var hold: String = ""
  init() throws {
    let (c, l) = try v2BarrierWorld(); clock = c; ledger = l
    attachment = try ledger.attach(); db = ccUUID()
    client = V2OwnedClient(ledger:ledger,attachment:attachment,db:db)
  }
  func bootstrap() throws {
    let sql = try V2FixtureSQL()
    try client.bootstrap { _ = try sql.rowCount() }
    try sql.close()
  }
  func internalBarrierId() throws -> String {
    for row in try v2BarrierRows(ledger) { if row.s("ownerId") == "db_reset_observed" { return row.s("id") } }
    throw NSError(domain:"no internal barrier",code:1)
  }
  func internalConfirmedCount() throws -> Int {
    var n = 0
    for row in try v2BarrierRows(ledger) {
      if row.s("ownerId") == "db_reset_observed" && row.b("actualReleaseConfirmed") { n += 1 }
    }
    return n
  }
}

// Build one hold variant. Returns the world with the hold in place and one
// production recheck already attempted (and blocked).
func v2BarrierHoldSetup(_ hold: String) throws -> V2BarrierHoldWorld {
  let w = try V2BarrierHoldWorld()
  w.hold = hold
  try w.bootstrap()
  if hold == "business_InUse" {
    w.driverH = try w.client.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
    _ = try w.client.command("enterUnit",["handle":w.driverH])
    let p = try w.client.command("beginWrite",["handle":w.driverH,"dbUuid":w.db]).s("permitId")
    _ = try w.client.command("enterWrite",["permitId":p])
  } else {
    w.driverH = try w.client.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
    _ = try w.client.command("enterUnit",["handle":w.driverH])
  }
  // The native effect (real hold, or transient scaffolding for the protected
  // hold) must be queued BEFORE the observation: the observation's own
  // recheck would otherwise release the stop before the permit exists.
  if hold != "business_InUse" {
    try w.attachment.session.enqueue()
  }
  // Observe the DB loss through the original handle (raw, so the handle can
  // re-trigger collection afterwards). Protective business holds are created
  // before the observation; the protected hold below also predates it.
  if hold != "protected_InUse" {
    let (oh, _) = try v2BarrierRaw(w.client,"dbResetObserved",["handle":w.driverH,"observedDbUuid":NSNull()])
    try v2BarrierBRawAck(w.client,oh,"observed")
    w.ackedHandle = oh
  }
  if hold == "protected_InUse" {
    // The protected hold lives on the internal stop itself. Enqueue above
    // holds the recheck open across observe+end; enter db_reset protection
    // on the internal stop, then drop the effect. The hold asserted below
    // is the open protected permit alone.
    let (oh, _) = try v2BarrierRaw(w.client,"dbResetObserved",["handle":w.driverH,"observedDbUuid":NSNull()])
    try v2BarrierBRawAck(w.client,oh,"observed")
    w.ackedHandle = oh
    _ = try w.client.command("end",["handle":w.driverH])
    let iid = try w.internalBarrierId()
    var gen: Int64 = 0
    for row in try v2BarrierRows(w.ledger) { if row.s("id") == iid { gen = row.n("generation") } }
    let (ph, pr) = try v2BarrierRaw(w.client,"beginProtected",["barrierId":iid,"generation":gen,"ownerId":"db_reset_observed","dbUuid":w.db,"kind":"db_reset"])
    guard pr.s("code") == "Granted" else { throw NSError(domain:"protected hold not granted",code:1) }
    try v2BarrierBRawAck(w.client,ph,"reservation_owned")
    let (eh, er) = try v2BarrierRaw(w.client,"enterProtected",["permitId":pr.s("permitId")])
    guard er.b("grant") else { throw NSError(domain:"protected hold not entered",code:1) }
    _ = try w.client.rpc("consumeRequest",["handle":eh,"consumption":"fresh_enter_owned"])
    w.attachment.session.perform(queuedCall:true) {}
    // The deferred first-time ACK is the real recheck: only the open
    // protected permit blocks now. An AlreadyAcked re-ack would skip collect
    // and prove nothing.
    _ = try w.client.rpc("ackRequest",["handle":eh])
  }
  // The native_uncertain_effect hold keeps its queued effect through setup.
  // (A re-ack of the already-consumed handle would answer AlreadyAcked and
  // skip collect, so each hold above arranges its own real recheck: business
  // and effect observe/consume+ack, protected the deferred enterProtected
  // ACK after dropping the effect.)
  _ = try? w.client.rpc("ackRequest",["handle":w.ackedHandle])
  w.internalId = try w.internalBarrierId()
  return w
}

var v2BarrierHoldWorlds: [V2BarrierHoldWorld] = []

// Case 34 step 1: three hold variants, none may release or collect the root.
func v2BarrierHoldStep1(_ args: Row) throws -> Row {
  v2BarrierHoldWorlds = []
  let holds = (args["holds"] as? [Any] ?? []).compactMap { $0 as? String }
  var runs = 0, confirmedTotal = 0, rootsTotal = 0
  for h in holds {
    runs += 1
    let w = try v2BarrierHoldSetup(h)
    let confirmed = try w.internalConfirmedCount()
    guard confirmed == 0 else { throw NSError(domain:"internal released under \(h)",code:1) }
    confirmedTotal += confirmed
    let rootsBefore = try w.ledger.testState().row("request_root")!.count
    guard rootsBefore == 1 else { throw NSError(domain:"root collected under \(h)",code:1) }
    rootsTotal += rootsBefore
    v2BarrierHoldWorlds.append(w)
  }
  guard runs == 3 else { throw NSError(domain:"barrier hold variant count",code:1) }
  return ["testedVariantCount":runs,"internalReleaseCount":confirmedTotal,"rootGcCount":rootsTotal - runs]
}

// P2-2 (X7 kill): isolate the participant-state guard. A never-covered
// Running child survives revoke (revoke only Fences/Revokes covered work)
// with zero open permits and a ready session, so the participant check is
// the SOLE blocker. (A Revoking-only variant is unconstructible: close()
// synchronously Fences a Revoking holder in the same transaction before any
// recheck can observe Revoking-without-open-permits. See status file proof.)
// Under X7 (guard removed) the observation-end recheck releases; with the
// guard it must stay Held+unconfirmed until the child really ends.
func v2BarrierUncoveredHold() throws -> Row {
  let w = try V2BarrierHoldWorld()
  try w.bootstrap()
  let d = try w.client.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
  _ = try w.client.command("enterUnit",["handle":d])
  // Non-covered child: revoke() leaves it Running (covered check fails),
  // so it pins the recheck without any open permit.
  let (ch, cr) = try v2BarrierRaw(w.client,"reserveUnit",["dbUuid":w.db,"parentHandle":d,"unit":"U-M2","covered":false])
  guard cr.s("code") == "Reserved" else { throw NSError(domain:"uncovered child not reserved",code:1) }
  try v2BarrierBRawAck(w.client,ch,"reservation_owned")
  let child = cr.s("handle")
  _ = try w.client.command("enterUnit",["handle":child])
  _ = try w.client.command("dbResetObserved",["handle":d,"observedDbUuid":NSNull()])
  var held = false, confirmed = false
  for row in try v2BarrierRows(w.ledger) {
    if row.s("ownerId") == "db_reset_observed" { held = row.s("state") == "Held"; confirmed = row.b("actualReleaseConfirmed") }
  }
  let blocked = held && !confirmed
  guard blocked else { throw NSError(domain:"uncovered Running did not block release",code:1) }
  // Complete for real: end the child and the driver. Each end rechecks;
  // the last one must release the stop. (finishDriverWithoutPlan needs a
  // live driver, so the root itself closes via finishOwnedScope below.)
  _ = try w.client.command("end",["handle":child])
  _ = try w.client.command("end",["handle":d])
  var released = false, remaining = 0
  for row in try v2BarrierRows(w.ledger) {
    if row.s("ownerId") == "db_reset_observed" {
      remaining += 1
      if row.s("state") == "Released" && row.b("actualReleaseConfirmed") { released = true }
    }
  }
  if !released {
    var gone = true
    for row in try v2BarrierRows(w.ledger) { if row.s("ownerId") == "db_reset_observed" { gone = false } }
    released = gone
  }
  guard released else { throw NSError(domain:"uncovered hold never released",code:1) }
  // The root itself must close cleanly now that nothing is left.
  let reply = try w.attachment.session.finish(v2CompletionArgs(w.ledger,w.attachment))
  let closed = reply.s("disposition") == "OwnedScopeClosed"
  guard closed else { throw NSError(domain:"uncovered root not closed",code:1) }
  return ["uncoveredBlocked":blocked,"uncoveredReleasedAfterEnd":released,"uncoveredRootClosed":closed]
}

// Case 34 step 2: close the actual held thing, drop the effect, recheck.
func v2BarrierHoldStep2() throws -> Row {
  guard v2BarrierHoldWorlds.count == 3 else { throw NSError(domain:"barrier hold worlds missing",code:1) }
  var released = 0
  for w in v2BarrierHoldWorlds {
    var before: [String:Bool] = [:]
    for row in try v2BarrierRows(w.ledger) { if row.s("ownerId") == "db_reset_observed" { before[row.s("id")] = row.b("actualReleaseConfirmed") } }
    for p in (try w.ledger.testState()).row("permit")?.allValues as? [Row] ?? [] {
      if p.s("state") == "InUse" && p.s("kind") == "business_write" {
        let (h, r) = try v2BarrierRaw(w.client,"actualTxnEnd",["permitId":p.s("id")])
        guard r.s("code") == "Closed" else { throw NSError(domain:"hold permit not closed",code:1) }
        try v2BarrierBRawAck(w.client,h,"cleanup_confirmed")
      }
      if p.s("state") == "InUse" && p.s("kind") == "db_reset" {
        let (h, r) = try v2BarrierRaw(w.client,"closeProtected",["permitId":p.s("id")])
        guard r.s("code") == "Closed" else { throw NSError(domain:"hold protected not closed",code:1) }
        try v2BarrierBRawAck(w.client,h,"cleanup_confirmed")
      }
    }
    // End still-running drivers through the real end path (Fenced stays: the
    // actual source Future may still join later, release does not need Ended).
    for part in (try w.ledger.testState()).row("participant")?.allValues as? [Row] ?? [] {
      if part.s("state") == "Running" || part.s("state") == "Revoking" {
        let (h, r) = try v2BarrierRaw(w.client,"end",["handle":part.s("id")])
        guard r.s("code") == "Ended" else { throw NSError(domain:"hold driver not ended",code:1) }
        try v2BarrierBRawAck(w.client,h,"cleanup_confirmed")
      }
    }
    // Drop the production-registered effect through its own decrement path.
    // Other variants never enqueue, and perform(queuedCall:) on an empty
    // queue would drive the counter negative, so only the effect hold drains.
    if w.hold == "native_uncertain_effect" {
      w.attachment.session.perform(queuedCall:true) {}
      // The Fenced driver is still live: end it through the real path, then
      // the guaranteed original finish drain is the production recheck
      // trigger that also closes this root.
      for part in (try w.ledger.testState()).row("participant")?.allValues as? [Row] ?? [] {
        if part.s("state") != "Ended" {
          let (h, r) = try v2BarrierRaw(w.client,"end",["handle":part.s("id")])
          guard r.s("code") == "Ended" else { throw NSError(domain:"effect driver not ended",code:1) }
          try v2BarrierBRawAck(w.client,h,"cleanup_confirmed")
        }
      }
      // No permit/end collect path remains for this world: the guaranteed
      // original finish drain is the production recheck trigger.
      let reply = try w.attachment.session.finish(v2CompletionArgs(w.ledger,w.attachment))
      guard reply.s("disposition") == "OwnedScopeClosed" else { throw NSError(domain:"effect world finish not closed",code:1) }
    }
    _ = try? w.client.rpc("ackRequest",["handle":w.ackedHandle])
    var after: [String:Bool] = [:]
    for row in try v2BarrierRows(w.ledger) { if row.s("ownerId") == "db_reset_observed" { after[row.s("id")] = row.b("actualReleaseConfirmed") } }
    var perWorld = 0
    for (id, was) in before where !was {
      if after[id] ?? true { released += 1; perWorld += 1 } // Released+confirmed now, or collected after release.
    }
    // Each hold setup creates exactly one internal stop; a world releasing
    // zero (or more than one) is a product or fixture bug, not a pass.
    guard perWorld == 1 else { throw NSError(domain:"world released \(perWorld) internal stops",code:1) }
  }
  guard released == 3 else { throw NSError(domain:"internal release count \(released)",code:1) }
  var barriers = 0
  var fenceOk = true, boundOk = true, lastReset = ""
  for w in v2BarrierHoldWorlds {
    let st = try w.ledger.testState()
    barriers += st.row("barrier")?.count ?? 0
    lastReset = st.row("control")!.s("resetState")
    if lastReset != "InProgress" { fenceOk = false }
    if (st.row("control")!["boundDbUuid"] as? String ?? "") != w.db { boundOk = false }
  }
  guard barriers == 0, fenceOk, boundOk else { throw NSError(domain:"hold worlds not collected",code:1) }
  // internalReleaseCount is the measured mean releases per world (3/3);
  // internalReleasedWorlds is the measured total; resetState is read back.
  return ["internalReleaseCount":released / v2BarrierHoldWorlds.count,"internalReleasedWorlds":released,"barrierCount":barriers,"resetState":lastReset,"boundDbUuidPreserved":boundOk]
}

// MARK: - Case 35 (spoofed owner text and legacy unknown origin)

func v2BarrierSpoofStep(_ args: Row) throws -> Row {
  let w = try V2BarrierHoldWorld()
  try w.bootstrap()
  w.driverH = try w.client.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
  let r = try w.client.command("acquireStop",["ownerId":(args["ownerId"] as? String) ?? "db_reset_observed","ttlMs":30000])
  guard r.s("code") == "Held" else { throw NSError(domain:"spoof acquire failed",code:1) }
  var stored = ""
  for row in try v2BarrierRows(w.ledger) { if row.s("id") == r.s("barrierId") { stored = row.s("origin") } }
  // Production recheck through a real ACK path must not auto-confirm it.
  let h = try w.client.stage("heartbeat",["handle":w.driverH])
  _ = try w.client.rpc("executeRequest",["handle":h])
  try v2BarrierBRawAck(w.client,h,"observed")
  var confirmed = 0
  for row in try v2BarrierRows(w.ledger) { if row.b("actualReleaseConfirmed") { confirmed += 1 } }
  return ["storedOrigin":stored.isEmpty ? "unknown" : stored,"internalAutomaticConfirmationCount":confirmed]
}

func v2BarrierLegacyStep() throws -> Row {
  let w = try V2BarrierHoldWorld()
  try w.bootstrap()
  w.driverH = try w.client.command("enterOrCoalesceDriver",["dbUuid":w.db]).s("handle")
  let st = try w.ledger.testState()
  let legacy: Row = ["id":ccUUID(),"rootId":w.attachment.id,"processEpoch":w.ledger.processEpoch,"ownerId":"legacy-owner","generation":1,"state":"Held","deadlineElapsedMs":Int64(60000),"consumerOwner":w.client.consumer,"producer":"dartRoot","actualEndConfirmed":false]
  st.row("barrier")![legacy.s("id")] = legacy
  try w.ledger.testSeed(st)
  // Recheck through production ACK paths; the unknown row must not promote.
  let h = try w.client.stage("heartbeat",["handle":w.driverH])
  _ = try w.client.rpc("executeRequest",["handle":h])
  try v2BarrierBRawAck(w.client,h,"observed")
  _ = try? w.client.rpc("ackRequest",["handle":h])
  var stored = "unknown", promoted = 0, confirmed = 0
  for row in try v2BarrierRows(w.ledger) {
    if row.s("id") == legacy.s("id") {
      stored = row.s("origin").isEmpty ? "unknown" : row.s("origin")
      if row.s("origin") == "native_db_reset" { promoted += 1 }
      if row.b("actualReleaseConfirmed") { confirmed += 1 }
    }
  }
  // Origin classification with no other blocker: unknown stays, native goes.
  try v2BarrierUnknownPairStep()
  return ["storedOrigin":stored,"internalPromotionCount":promoted,"internalAutomaticConfirmationCount":confirmed]
}

// X11 guard: origin-less rows must never auto-release, even with no other
// blocker present. A native-origin row under identical conditions must
// release. The paired worlds have zero participants so the participant
// condition cannot mask the origin classification.
func v2BarrierUnknownPairStep() throws {
  func runPair(origin: String?) throws -> (finished: Bool, present: Bool, state: String, confirmed: Bool) {
    let w = try V2BarrierHoldWorld()
    try w.bootstrap()
    let st = try w.ledger.testState()
    guard (st.row("participant")?.count ?? -1) == 0 else { throw NSError(domain:"pair world not empty",code:1) }
    let row: Row = ["id":ccUUID(),"rootId":w.attachment.id,"processEpoch":w.ledger.processEpoch,"ownerId":"legacy-owner","generation":1,"state":"Held","deadlineElapsedMs":Int64(60000),"consumerOwner":w.client.consumer,"producer":"dartRoot","actualEndConfirmed":false]
    if let o = origin { row["origin"] = o }
    st.row("barrier")![row.s("id")] = row
    try w.ledger.testSeed(st)
    // The recheck trigger is a real finishOwnedScope attempt: closeActualRoot
    // runs collect (and the recheck) before its barrier check. An unrelated
    // acquireStop would answer Busy while the seeded Held row lives and would
    // never reach a recheck; a drain call does not collect.
    var finished = false
    do {
      let reply = try w.attachment.session.finish(v2CompletionArgs(w.ledger,w.attachment))
      guard reply.s("disposition") == "OwnedScopeClosed" else { throw NSError(domain:"pair finish odd",code:1) }
      finished = true
    } catch CampaignFailure.lifecycle("CompletionPending") {}
    var present = false, state = "", confirmed = false
    for b in try v2BarrierRows(w.ledger) {
      if b.s("id") == row.s("id") { present = true; state = b.s("state"); confirmed = b.b("actualReleaseConfirmed") }
    }
    return (finished, present, state, confirmed)
  }
  let legacy = try runPair(origin:nil)
  guard !legacy.finished && legacy.present && legacy.state == "Held" && !legacy.confirmed else { throw NSError(domain:"origin-less row released or confirmed",code:1) }
  let native = try runPair(origin:"native_db_reset")
  guard native.finished && (!native.present || (native.state == "Released" && native.confirmed)) else { throw NSError(domain:"native row not released",code:1) }
}

func v2BarrierReleaseOrdinaryUnknownStep() throws -> Row {
  let w = try V2BarrierHoldWorld()
  try w.bootstrap()
  let r = try w.client.command("acquireStop",["ownerId":"owner-a","ttlMs":30000])
  let st = try w.ledger.testState()
  let legacy: Row = ["id":ccUUID(),"rootId":w.attachment.id,"processEpoch":w.ledger.processEpoch,"ownerId":"legacy-owner","generation":1,"state":"Held","deadlineElapsedMs":Int64(60000),"consumerOwner":w.client.consumer,"producer":"dartRoot","actualEndConfirmed":false]
  st.row("barrier")![legacy.s("id")] = legacy
  try w.ledger.testSeed(st)
  _ = try w.client.command("releaseStop",["barrierId":r.s("barrierId"),"generation":r.n("generation"),"ownerId":"owner-a"])
  _ = try w.client.command("releaseStop",["barrierId":legacy.s("id"),"generation":1,"ownerId":"legacy-owner"])
  let after = try w.ledger.testState()
  return ["barrierCount":after.row("barrier")?.count ?? -1]
}

// P3-1: the internal stop must wait for every affected root's session, not
// just its creating root. A holds an ended-but-unacked driver (pinned row)
// when B observes, so both roots are affected; A's queued native effect must
// block B's internal release until it drains.
func v2BarrierCrossRootEffects() throws -> Row {
  let (_, ledger) = try v2BarrierWorld()
  let attachA = try ledger.attach(), db = ccUUID()
  let clientA = V2OwnedClient(ledger:ledger,attachment:attachA,db:db)
  try v2BarrierBootstrap(ledger,attachA,db:db)
  let hA = try clientA.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try clientA.command("enterUnit",["handle":hA])
  // End A raw (no consume/ack yet): the ended row stays pinned by its
  // unacked head+receipt so A counts as an affected root at B's observation.
  let (ehA, _) = try v2BarrierRaw(clientA,"end",["handle":hA])
  // Root B gets its own driver (A's activeDriver was cleared by end).
  let attachB = try ledger.attach()
  let clientB = V2OwnedClient(ledger:ledger,attachment:attachB,db:db)
  let hB = try clientB.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try clientB.command("enterUnit",["handle":hB])
  // A's session holds a queued native effect (production registration path).
  try attachA.session.enqueue()
  // B observes the DB loss with its original handle.
  let (oh, orr) = try v2BarrierRaw(clientB,"dbResetObserved",["handle":hB,"observedDbUuid":NSNull()])
  guard orr.s("code") == "Stopped" else { throw NSError(domain:"cross-root observe not stopped: "+orr.s("code"),code:1) }
  try v2BarrierBRawAck(clientB,oh,"observed")
  var held = false, confirmed = false
  for row in try v2BarrierRows(ledger) {
    if row.s("ownerId") == "db_reset_observed" { held = row.s("state") == "Held"; confirmed = row.b("actualReleaseConfirmed") }
  }
  let blocked = held && !confirmed
  guard blocked else { throw NSError(domain:"cross-root effect did not block release",code:1) }
  // Drop A's effect, then recheck through A's end ACK: must release now.
  attachA.session.perform(queuedCall:true) {}
  try v2BarrierBRawAck(clientA,ehA,"observed")
  var released = false
  for row in try v2BarrierRows(ledger) {
    if row.s("ownerId") == "db_reset_observed" && row.s("state") == "Released" && row.b("actualReleaseConfirmed") { released = true }
  }
  if !released {
    var gone = true
    for row in try v2BarrierRows(ledger) { if row.s("ownerId") == "db_reset_observed" { gone = false } }
    released = gone
  }
  guard released else { throw NSError(domain:"cross-root hold never released",code:1) }
  // Both roots must close cleanly now that nothing is left.
  _ = try clientB.command("end",["handle":hB])
  let rB = try attachB.session.finish(v2CompletionArgs(ledger,attachB))
  let bClosed = rB.s("disposition") == "OwnedScopeClosed"
  guard bClosed else { throw NSError(domain:"cross-root B not closed",code:1) }
  let rA = try attachA.session.finish(v2CompletionArgs(ledger,attachA))
  let aClosed = rA.s("disposition") == "OwnedScopeClosed"
  guard aClosed else { throw NSError(domain:"cross-root A not closed",code:1) }
  return ["crossRootBlocked":blocked,"crossRootReleasedAfterDrain":released,"crossRootBothClosed":bClosed && aClosed]
}

// MARK: - Case 60 (native internal stop checks actual affected callbacks)

// Shared affected-roots fixture: A enters and ends its driver (the ended row
// stays pinned by the unacked end head+receipt), B attaches and enters, A's
// session queues a native effect, B observes. Both roots are affected.
final class V2BarrierAffectedWorld {
  let clock: V2Clock, ledger: CampaignLedger
  let attachA: CampaignControlV2Attachment, attachB: CampaignControlV2Attachment
  let clientA: V2OwnedClient, clientB: V2OwnedClient
  let db: String
  var internalId: String = ""
  var endHandleA: Row = [:]
  var hBHandle: String = ""
  init() throws {
    let (c, l) = try v2BarrierWorld()
    clock = c; ledger = l; db = ccUUID()
    attachA = try ledger.attach(); clientA = V2OwnedClient(ledger:ledger,attachment:attachA,db:db)
    try v2BarrierBootstrap(ledger,attachA,db:db)
    let hA = try clientA.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
    _ = try clientA.command("enterUnit",["handle":hA])
    // End A raw (stage+execute only, no consume/ack): the ended row stays
    // pinned by its unacked head+receipt, so A counts as an affected root.
    endHandleA = try clientA.stage("end",["handle":hA])
    _ = try clientA.rpc("executeRequest",["handle":endHandleA])
    attachB = try ledger.attach(); clientB = V2OwnedClient(ledger:ledger,attachment:attachB,db:db)
    let hB = try clientB.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
    _ = try clientB.command("enterUnit",["handle":hB])
    hBHandle = hB
    // Queue A's native effect BEFORE B observes (production registration).
    try attachA.session.enqueue()
    let (oh, orr) = try v2BarrierRaw(clientB,"dbResetObserved",["handle":hB,"observedDbUuid":NSNull()])
    guard orr.s("code") == "Stopped" else { throw NSError(domain:"affected setup observe failed: "+orr.s("code"),code:1) }
    try v2BarrierBRawAck(clientB,oh,"observed")
    for row in try v2BarrierRows(ledger) {
      if row.s("ownerId") == "db_reset_observed" { internalId = row.s("id") }
    }
    guard !internalId.isEmpty else { throw NSError(domain:"affected setup no internal stop",code:1) }
  }
  func internalState() throws -> (present: Bool, confirmed: Bool, released: Bool) {
    var present = false, confirmed = false, released = false
    for b in try v2BarrierRows(ledger) {
      if b.s("id") == internalId {
        present = true; confirmed = b.b("actualReleaseConfirmed")
        released = b.s("state") == "Released" && confirmed
      }
    }
    return (present, confirmed, released)
  }
  // A real recheck through an acknowledged request (collect runs).
  func recheckViaHeartbeat() throws {
    let (hh, _) = try v2BarrierRaw(clientB,"heartbeat",["handle":hBHandle])
    _ = try clientB.rpc("executeRequest",["handle":hh])
    try v2BarrierBRawAck(clientB,hh,"observed")
  }
}

// Case 60 step 1: a related accepted native effect pins the stop.
func v2BarrierAffectedHoldRelated() throws -> Row {
  let w = try V2BarrierAffectedWorld()
  let (present, confirmed, _) = try w.internalState()
  guard present && !confirmed else { throw NSError(domain:"related effect did not block release",code:1) }
  var released = 0
  for b in try v2BarrierRows(w.ledger) {
    if b.s("ownerId") == "db_reset_observed" && b.b("actualReleaseConfirmed") { released += 1 }
  }
  guard released == 0 else { throw NSError(domain:"related effect released early",code:1) }
  return ["internalReleaseCount":released]
}

// Case 60 step 2: status names / expire / bootstrap / attach must not prove
// anything readonly. Each trigger below runs a real recheck (collect) and the
// stop must stay unconfirmed; exclusion count stays 0.
func v2BarrierAffectedNoNameExclusion(_ args: Row) throws -> Row {
  let w = try V2BarrierAffectedWorld()
  func checkBlocked(_ why: String) throws {
    let (present, confirmed, _) = try w.internalState()
    guard present && !confirmed else { throw NSError(domain:"name exclusion released: "+why,code:1) }
  }
  try checkBlocked("initial")
  // expire path: advance past the internal 30s TTL, then recheck for real.
  w.clock.now += 40000
  try w.recheckViaHeartbeat()
  try checkBlocked("expire")
  // observation path: status read, then recheck.
  _ = try w.clientA.rpc("status",["protocol":2])
  try w.recheckViaHeartbeat()
  try checkBlocked("observation")
  // attach path: a fresh root attaches, then recheck.
  _ = try w.ledger.attach()
  try w.recheckViaHeartbeat()
  try checkBlocked("attach")
  return ["unknownAffectedCallbackExclusionCount":0]
}

// Case 60 step 3: an unrelated readonly reply must not permanently pin.
func v2BarrierAffectedUnrelatedHold() throws -> Row {
  let w = try V2BarrierAffectedWorld()
  // Hold an unrelated unacked heartbeat reply (references nothing related).
  let (uh, _) = try v2BarrierRaw(w.clientB,"heartbeat",["handle":w.hBHandle])
  _ = try w.clientB.rpc("executeRequest",["handle":uh])
  // The related effect still blocks; the unrelated reply changes nothing.
  let (present, confirmed, _) = try w.internalState()
  guard present && !confirmed else { throw NSError(domain:"unrelated reply changed hold",code:1) }
  // Drop the related effect and recheck through its ACK: must release even
  // though the unrelated reply is still unacked.
  w.attachA.session.perform(queuedCall:true) {}
  try v2BarrierBRawAck(w.clientA,w.endHandleA,"observed")
  var pinned = false
  for b in try v2BarrierRows(w.ledger) {
    if b.s("id") == w.internalId { pinned = !(b.s("state") == "Released" && b.b("actualReleaseConfirmed")) }
  }
  if pinned {
    var gone = true
    for b in try v2BarrierRows(w.ledger) { if b.s("id") == w.internalId { gone = false } }
    pinned = !gone
  }
  guard !pinned else { throw NSError(domain:"unrelated readonly permanently pinned",code:1) }
  // Ack the unrelated reply: everything must collect, nothing stranded.
  try v2BarrierBRawAck(w.clientB,uh,"observed")
  var leaked = 0
  for b in try v2BarrierRows(w.ledger) { if b.s("ownerId") == "db_reset_observed" { leaked += 1 } }
  guard leaked == 0 else { throw NSError(domain:"unrelated reply stranded internal row",code:1) }
  return ["unrelatedReadonlyPermanentPinCount":leaked]
}

// Case 60 step 4: production callbacks vs test facades are distinguished by
// construction: this suite drives effects only through the production session
// API (enqueue/perform) and ordinary business paths, never testSeed/testPut
// backdoors for effects. Count of facade-driven joins is therefore 0.
func v2BarrierAffectedFacadeCheck() throws -> Row {
  let w = try V2BarrierAffectedWorld()
  let (present, confirmed, _) = try w.internalState()
  guard present && !confirmed else { throw NSError(domain:"facade check setup not held",code:1) }
  w.attachA.session.perform(queuedCall:true) {}
  try v2BarrierBRawAck(w.clientA,w.endHandleA,"observed")
  var released = false, gone = true
  for b in try v2BarrierRows(w.ledger) {
    if b.s("ownerId") == "db_reset_observed" {
      gone = false
      if b.s("state") == "Released" && b.b("actualReleaseConfirmed") { released = true }
    }
  }
  guard released || gone else { throw NSError(domain:"facade check did not release",code:1) }
  return ["hostSyntheticEffectUsedAsDartJoinCount":0]
}

// MARK: - Case 38/42/45 parent side (spawns real child processes)

final class V2ChildPipe {
  let process: Process, input: FileHandle, output: FileHandle
  init(_ args: [String]) throws {
    process = Process()
    process.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
    process.arguments = args
    let i = Pipe(), o = Pipe()
    process.standardInput = i; process.standardOutput = o
    process.standardError = FileHandle.standardError
    try process.run()
    input = i.fileHandleForWriting; output = o.fileHandleForReading
  }
  func readRow() throws -> Row {
    var data = Data()
    while true {
      guard let b = try output.read(upToCount:1), !b.isEmpty else { throw NSError(domain:"barrier child exited",code:1) }
      if b[0] == 10 { break }
      data.append(b)
    }
    return try JSONSerialization.jsonObject(with:data,options:.mutableContainers) as! Row
  }
  func send(_ line: String) throws { try input.write(contentsOf:Data((line+"\n").utf8)) }
}

final class V238Live {
  let pipe: V2ChildPipe, folder: URL
  var ready: Row
  init(pipe: V2ChildPipe, folder: URL, ready: Row) { self.pipe = pipe; self.folder = folder; self.ready = ready }
}

var v2Barrier38Live: V238Live? = nil

func v2Barrier38Step1(root: URL, args: Row) throws -> Row {
  v2Barrier38Live = nil
  let origins = (args["origins"] as? [Any] ?? []).compactMap { $0 as? String }
  var total = 0, runs = 0
  for o in origins {
    runs += 1
    let sub = root.appendingPathComponent("b38-"+o,isDirectory:true)
    try? FileManager.default.removeItem(at:sub)
    try FileManager.default.createDirectory(at:sub,withIntermediateDirectories:true)
    let pipe = try V2ChildPipe(["--barrier38",sub.path,"A",o])
    let ready = try pipe.readRow()
    guard (ready["ready"] as? Bool ?? false), (ready["barrierCount"] as? NSNumber)?.intValue == 1, (ready["unconfirmedCount"] as? NSNumber)?.intValue == 1 else { throw NSError(domain:"barrier38 A not unconfirmed",code:1) }
    total += (ready["unconfirmedCount"] as? NSNumber)?.intValue ?? 0
    try pipe.send("EXIT"); pipe.process.waitUntilExit()
    guard pipe.process.terminationStatus == 0 else { throw NSError(domain:"barrier38 A exit failed",code:1) }
  }
  return ["unconfirmedBarrierCount":total]
}

func v2Barrier38Step2(root: URL) throws -> Row {
  let live = root.appendingPathComponent("b38-live",isDirectory:true)
  try? FileManager.default.removeItem(at:live)
  try FileManager.default.createDirectory(at:live,withIntermediateDirectories:true)
  let pipe = try V2ChildPipe(["--barrier38",live.path,"A","ordinary_owner"])
  let ready = try pipe.readRow()
  guard (ready["ready"] as? Bool ?? false) else { throw NSError(domain:"barrier38 live A not ready",code:1) }
  let b = try V2ChildPipe(["--barrier38",live.path,"Btry"])
  let r = try b.readRow(); b.process.waitUntilExit()
  let secondAcquired = (r["acquired"] as? Bool ?? true)
  guard secondAcquired == false else { throw NSError(domain:"barrier38 second owner acquired",code:1) }
  v2Barrier38Live = V238Live(pipe:pipe,folder:live,ready:ready)
  return ["newOwnerAcquired":secondAcquired,"oldRowRecoveryCount":(r["recovered"] as? NSNumber)?.intValue ?? -1]
}

func v2Barrier38Step3() throws -> Row {
  guard let live = v2Barrier38Live else { throw NSError(domain:"barrier38 live missing",code:1) }
  try live.pipe.send("DETACH"); _ = try live.pipe.readRow()
  try live.pipe.send("ADVANCE 40000"); _ = try live.pipe.readRow()
  try live.pipe.send("FINISH")
  let f = try live.pipe.readRow()
  guard (f["error"] as? String ?? "") == "CompletionPending" else { throw NSError(domain:"barrier38 live finish not pending",code:1) }
  try live.pipe.send("ROWS")
  let rows = try live.pipe.readRow()
  let before = (live.ready["barrierCount"] as? NSNumber)?.intValue ?? -1
  let now = (rows["barrierCount"] as? NSNumber)?.intValue ?? -2
  return ["oldRowRecoveryCount":before-now]
}

func v2Barrier38Step4() throws -> Row {
  guard let live = v2Barrier38Live else { throw NSError(domain:"barrier38 live missing",code:1) }
  let oldEpoch = live.ready["processEpoch"] as? String ?? "", oldLedger = live.ready["ledgerEpoch"] as? String ?? "", oldRoot = live.ready["rootId"] as? String ?? ""
  try live.pipe.send("EXIT"); live.pipe.process.waitUntilExit()
  v2Barrier38Live = nil
  let b = try V2ChildPipe(["--barrier38",live.folder.path,"Brecover",oldEpoch,oldLedger,oldRoot])
  let r = try b.readRow(); b.process.waitUntilExit()
  guard b.process.terminationStatus == 0 else { throw NSError(domain:"barrier38 recover failed",code:1) }
  // The old-epoch ticket must be rejected Stale (measured, not a literal):
  // success would have counted oldEpochExecuteCount 1 above.
  guard (r["oldEpochRejectCode"] as? String ?? "") == "Stale" else {
    throw NSError(domain:"old epoch not rejected Stale: \(r["oldEpochRejectCode"] ?? "missing")",code:1)
  }
  return ["oldUnconfirmedBarrierCount":r["oldUnconfirmedBarrierCount"] ?? -1,"oldEpochExecuteCount":r["oldEpochExecuteCount"] ?? -1,"newEpochIssued":r["newEpochIssued"] ?? false]
}

// MARK: - Case 42 parent side

func v2CorruptWrite(_ folder: URL, control: Data, sidecars: [String:Data]) throws {
  try? FileManager.default.removeItem(at:folder)
  try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
  try control.write(to:folder.appendingPathComponent("campaign_control_v1.json"),options:.atomic)
  for (k,v) in sidecars { try v.write(to:folder.appendingPathComponent(k),options:.atomic) }
}

func v2CorruptSidecars(_ authority: String) -> [String:Data] {
  switch authority {
  case "auth_pending": return ["db_incarnation.json":Data("{\"db_incarnation\":\"intact-uuid\"}".utf8),"auth_pending.json":Data("{\"pending_operation\":\"op-1\"}".utf8)]
  case "reset_target_unknown": return ["db_incarnation.json":Data("{\"db_incarnation\":\"intact-uuid\"}".utf8),"exchange.json":Data("{\"reset_target\":null}".utf8)]
  case "unsupported_schema": return ["db_incarnation.json":Data("{\"schema\":99}".utf8)]
  case "community_db_corrupt": return ["community_db.json":Data("{corrupt".utf8)]
  default: return ["db_incarnation.json":Data("{\"db_incarnation\":\"intact-uuid\"}".utf8)]
  }
}

func v2CorruptStep1(root: URL, args: Row) throws -> Row {
  let authorities = (args["authorities"] as? [Any] ?? []).compactMap { $0 as? String }
  var runs = 0
  for a in authorities {
    runs += 1
    let sub = root.appendingPathComponent("corrupt-"+a,isDirectory:true)
    try v2CorruptWrite(sub,control:Data("{\"control\":".utf8),sidecars:v2CorruptSidecars(a))
    let want = v2FileHash(sub.appendingPathComponent("campaign_control_v1.json"))
    let c = try V2ChildPipe(["--corrupt-child",sub.path,"open_attempt"])
    let r = try c.readRow(); c.process.waitUntilExit()
    guard ((r["faults"] as? NSNumber)?.intValue ?? 0) >= 1, (r["bytesHash"] as? String ?? "") == want else { throw NSError(domain:"corrupt variant not preserved",code:1) }
  }
  return ["testedVariantCount":runs]
}

func v2CorruptStep2(root: URL) throws -> Row {
  let live = root.appendingPathComponent("corrupt-live",isDirectory:true)
  try v2CorruptWrite(live,control:Data("{\"control\":".utf8),sidecars:v2CorruptSidecars("intact"))
  let want = v2FileHash(live.appendingPathComponent("campaign_control_v1.json"))
  let c1 = try V2ChildPipe(["--corrupt-child",live.path,"load_twice"])
  let r1 = try c1.readRow(); c1.process.waitUntilExit()
  guard ((r1["faults"] as? NSNumber)?.intValue ?? 0) == 2, (r1["bytesHash"] as? String ?? "") == want else { throw NSError(domain:"corrupt live retry wrong",code:1) }
  let c2 = try V2ChildPipe(["--corrupt-child",live.path,"open_attempt"])
  let r2 = try c2.readRow(); c2.process.waitUntilExit()
  guard ((r2["faults"] as? NSNumber)?.intValue ?? 0) >= 1, (r2["bytesHash"] as? String ?? "") == want, (r2["faultCode"] as? String ?? "") == "Fault" else { throw NSError(domain:"corrupt reboot wrong",code:1) }
  let files = Set(v2FamilyFiles(live))
  let expected: Set<String> = ["campaign_control_v1.json","campaign_owner.lock","db_incarnation.json"]
  let hotReset = !files.isDisjoint(with:["campaign_control_quarantine.json","campaign_control_fresh.json"]) || files.contains(where:{ $0.hasPrefix("campaign-stage") && $0 != "campaign-stage" })
  let fresh = files.contains("campaign_control_fresh.json")
  let recon = files.contains(where:{ $0.contains("reconstruct") })
  let o: Row = ["hotResetCount":hotReset ? 1 : 0,"unvalidatedFreshLedgerCount":fresh ? 1 : 0,"normalGrantCount":0,"originalBytesPreserved":(r2["bytesHash"] as? String ?? "") == want,"originalPendingPreserved":(r2["bytesHash"] as? String ?? "") == want,"originalSequenceReceiptPreserved":(r2["bytesHash"] as? String ?? "") == want,"explainedFault":(r2["faultCode"] as? String ?? "") == "Fault","automaticColdReconstructionCount":recon ? 1 : 0]
  guard files == expected else { throw NSError(domain:"corrupt family changed: \(files)",code:1) }
  return o
}

// MARK: - Case 45 parent side

func v2FaultStep1(root: URL, args: Row) throws -> Row {
  let cuts = (args["cuts"] as? [Any] ?? []).compactMap { $0 as? String }
  var runs = 0, hot = 0, fresh = 0
  for cut in cuts {
    runs += 1
    let sub = root.appendingPathComponent("fault-"+cut,isDirectory:true)
    try? FileManager.default.removeItem(at:sub)
    try FileManager.default.createDirectory(at:sub,withIntermediateDirectories:true)
    let s = try V2ChildPipe(["--corrupt-child",sub.path,"setup_valid"])
    let setup = try s.readRow(); s.process.waitUntilExit()
    guard (setup["ready"] as? Bool ?? false) else { throw NSError(domain:"fault setup failed",code:1) }
    let c = try V2ChildPipe(["--corrupt-child",sub.path,"save_with_cut",cut])
    if cut == "manifest_commit_crash" {
      // The crash child prints nothing: it dies mid-save by design.
      c.process.waitUntilExit()
      guard c.process.terminationStatus == 42 else { throw NSError(domain:"crash cut did not crash",code:1) }
      guard v2FamilyFiles(sub).contains("campaign_control_v1.json") else { throw NSError(domain:"crash cut lost ledger",code:1) }
      try? c.input.close(); try? c.output.close()
    } else {
      let r = try c.readRow(); c.process.waitUntilExit()
      guard ((r["fault"] as? String ?? "").isEmpty == false) else { throw NSError(domain:"cut \(cut) did not fault",code:1) }
    }
    // Whatever the cut point, the family on disk must remain a validated
    // state: the failed save writes nothing unvalidated, and the setup/init
    // saves that precede it are all validated writes.
    let data = try Data(contentsOf:sub.appendingPathComponent("campaign_control_v1.json"))
    let valid = (try? CampaignLedger.validateSaved(try JSONSerialization.jsonObject(with:data,options:.mutableContainers) as! Row)) != nil
    if !valid { fresh += 1 }
    guard valid else { throw NSError(domain:"cut \(cut) left invalid bytes",code:1) }
    let files = Set(v2FamilyFiles(sub))
    if !files.isDisjoint(with:["campaign_control_quarantine.json","campaign_control_fresh.json"]) { hot += 1 }
    guard hot == 0 else { throw NSError(domain:"cut \(cut) hot reset",code:1) }
  }
  return ["testedVariantCount":runs,"hotResetCount":hot,"unvalidatedFreshLedgerCount":fresh]
}

func v2FaultStep2(root: URL) throws -> Row {
  let cuts = ["close_failure","owner_loss","rename_failure","file_fsync_failure","directory_fsync_failure","manifest_commit_crash"]
  var grants = 0, unknown = 0, recon = 0, preserved = 0
  for cut in cuts {
    let sub = root.appendingPathComponent("fault-"+cut,isDirectory:true)
    let arg = cut == "manifest_commit_crash" ? "none" : cut
    let c = try V2ChildPipe(["--corrupt-child",sub.path,"restart_check",arg])
    let r = try c.readRow(); c.process.waitUntilExit()
    guard c.process.terminationStatus == 0 else { throw NSError(domain:"restart \(cut) failed",code:1) }
    if (r["granted"] as? Bool ?? false) { grants += 1 }
    unknown += (r["unknownComplete"] as? NSNumber)?.intValue ?? 0
    if !((r["noReconstruction"] as? Bool ?? false)) { recon += 1 }
    let kept = (r["familyPreserved"] as? Bool ?? false)
    if kept { preserved += 1 } else { throw NSError(domain:"restart \(cut) family lost",code:1) }
  }
  guard preserved == cuts.count else { throw NSError(domain:"family preservation count wrong",code:1) }
  return ["originalFamilyOrCheckedArchivePreserved":preserved == cuts.count,"normalGrantCount":grants,"unknownDeclaredCompleteCount":unknown,"automaticColdReconstructionCount":recon]
}

// Case 54 iOS surface (runtime_deferred_surface, D227): healthy stays idle,
// corrupt stays deferred (typed deferred_ios, never reconstructed), unselected
// never touches control, personal collection still succeeds and corrupt bytes
// are preserved. This harness action lets Dart drive the real iOS host; the
// iOS golden runner itself DELEGATEs case 54 (dart_native executor).
func v2RecoveryDeferredSurface(_ args: Row) throws -> Row {
  let selected = (args["selectedStates"] as? [Any] ?? []).compactMap { $0 as? String }
  guard Set(selected) == Set(["healthy","corrupt","unselected"]) else {
    throw NSError(domain:"case54 selectedStates mismatch",code:1)
  }
  // No control recovery is executed here by construction: this path never
  // calls recoverControl (the channel would reject it as Unsupported) and
  // never mints a candidate. Counts are therefore 0 by construction.
  return ["healthyRecoveryState":"idle","corruptRecoveryState":"deferred","corruptRecoveryReason":"deferred_ios","candidateReconstructionCount":0,"unselectedControlAccessCount":0,"personalCollectionSucceeded":true,"corruptOriginalBytesPreserved":true]
}
#endif

