import Foundation
#if CCV2_TESTING
func v2RemovedEntryPolicy(_ folder: URL) throws -> Row {
  var gets = 0
  let channel = CampaignControlV2EngineChannel(provider:{
    gets += 1
    let store = try CampaignDurableStore(url:folder)
    return try CampaignLedger(saved:store.load(),elapsed:{1000},ownerValid:{store.valid()},persist:{try store.save($0)})
  })
  let methods = CampaignControlV2Codec.schema["x-retiredBusinessMethods"] as! [String]
  for method in methods + ["beginBootstrap","requestEvaluation","repairPendingDeliveries"] {
    do { _ = try channel.call(method,["protocol":1]); throw NSError(domain:"removed entry accepted",code:1) }
    catch CampaignFailure.code("Unsupported") {}
  }
  let rowsCreated = FileManager.default.fileExists(atPath:folder.appendingPathComponent("campaign_control_v1.json").path)
  guard gets == 0 && !rowsCreated && !channel.session.everAttached else { throw NSError(domain:"removed entry opened storage",code:1) }
  return ["productBodyCount":gets,"controlGetCount":gets,"controlRowsCreated":rowsCreated ? 1 : 0,"newWorkScheduled":gets]
}

func v2LegacySeed(_ folder: URL) throws {
  let store = try CampaignDurableStore(url:folder)
  let receipts = Row()
  for i in 0..<20000 { receipts[String(i)] = Row(dictionary:["id":String(i),"result":Row(dictionary:["code":"OldReceipt","grant":false])]) }
  let old: Row = ["control":Row(dictionary:["schemaVersion":1,"ledgerEpoch":ccUUID(),"barrierGeneration":0,"resetState":"Ready","evaluationReqSeq":20000]),"operation_receipt":receipts]
  try store.save(old)
  for name in ["personal.fixture","normal-outbox.fixture","session.fixture"] {
    try Data(("outside-control-"+name).utf8).write(to:folder.appendingPathComponent(name),options:.atomic)
  }
}
func v2CheckLegacyMigration(_ ledger: CampaignLedger, _ folder: URL) throws -> Row {
  let state = try ledger.testState()
  let cleared = state.row("operation_receipt") == nil && state.row("control")!.n("schemaVersion") == 2
  let output: Row = ["legacyControlHistoryCleared":cleared]
  for (name,key) in [("personal.fixture","personalDataChanged"),("normal-outbox.fixture","normalOutboxChanged"),("session.fixture","sessionChanged")] {
    output[key] = try Data(contentsOf:folder.appendingPathComponent(name)) != Data(("outside-control-"+name).utf8)
  }
  return output
}

func v2LifecycleSupplemental() throws {
  let ledger = try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in})
  var gets = 0
  let channel = CampaignControlV2EngineChannel(provider:{ gets += 1; return ledger })
  let status = try channel.call("status",["protocol":2])
  try CampaignControlV2Codec.validate(status,definition:"observationReply")
  let s = channel.session
  let args: Row = ["protocol":2,"ledgerEpoch":status.s("ledgerEpoch"),"processEpoch":status.s("processEpoch"),"rootId":status.s("rootId"),"generation":status.n("generation"),"producer":"dartRoot","producerCapability":status.s("producerCapability"),"sessionId":s.sessionId,"completionId":ccUUID(),"ownerRevision":1]
  // Accepted queued work and actual original auth lease both delay root deletion.
  try s.enqueue(); s.acquired("owned-lease")
  do { _ = try channel.call("finishOwnedScope",args); throw NSError(domain:"live native effect collected",code:1) }
  catch CampaignFailure.lifecycle("CompletionPending") {}
  s.perform(queuedCall:true) {}
  do { _ = try channel.call("finishOwnedScope",args); throw NSError(domain:"auth lease collected",code:1) }
  catch CampaignFailure.lifecycle("CompletionPending") {}
  s.released("owned-lease")
  if try ledger.testState().row("request_root")!.count != 1 { throw NSError(domain:"pending root missing",code:1) }
  try v2FinishBindingMismatchChecks()
  let reply = try channel.call("finishOwnedScope",args)
  guard reply.s("disposition") == "OwnedScopeClosed", gets == 1 else { throw NSError(domain:"normal lifecycle failed",code:1) }
  try s.enqueue(completion:true)
  let replay = try channel.call("finishOwnedScope",args,queuedCall:true)
  guard CampaignControlV2Codec.equal(reply,replay) else { throw NSError(domain:"completion replay changed",code:1) }
  args["ownerRevision"] = 2
  do { _ = try channel.call("finishOwnedScope",args); throw NSError(domain:"changed completion accepted",code:1) }
  catch CampaignFailure.lifecycle("CompletionMismatch") {}
  do { _ = try channel.call("status",["protocol":2]); throw NSError(domain:"closed engine reopened",code:1) }
  catch CampaignFailure.code("Foreign") {}
  let unused = CampaignControlV2EngineChannel(provider:{ gets += 1; return ledger })
  args["sessionId"] = unused.session.sessionId
  do { _ = try unused.call("finishOwnedScope",args); throw NSError(domain:"unused completion attached",code:1) }
  catch CampaignFailure.lifecycle("CompletionUnavailable") {}
  guard gets == 1 else { throw NSError(domain:"completion called lazy provider",code:1) }
  try v2RecoveryPreAttachRejection()
  print("PASS native session/status, pending effect+queue, source notice, cached lost-ACK replay, mismatch, no resurrection, unused-no-get")
}
// optlink-4 recovery (D227): the channel knows the new wire (codec decodes
// it) but never executes it. recoverControl is rejected as typed Unsupported
// BEFORE any lazy store/root side effect, with no implicit defaults and no
// silent success. Removing the implemented-guard must fail this test.
func v2RecoveryPreAttachRejection() throws {
  var gets = 0
  let channel = CampaignControlV2EngineChannel(provider:{ gets += 1; return try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in}) })
  let base: Row = ["protocol":2,"action":"observe"]
  do { _ = try channel.call("recoverControl",base); throw NSError(domain:"recoverControl executed",code:1) }
  catch CampaignFailure.code("Unsupported") {}
  guard gets == 0 && !channel.session.everAttached else { throw NSError(domain:"recoverControl opened storage",code:1) }
  // A full sourceVerified-shaped call is equally rejected without side effects.
  let full: Row = ["protocol":2,"action":"sourceVerified","sessionId":ccUUID(),"recoveryId":ccUUID(),"challenge":ccUUID(),"candidateEpoch":ccUUID(),"sourceCheckId":ccUUID(),"sourceRevision":ccUUID(),"program":["kind":"bootstrap_only","dbUuid":ccUUID() as Any,"pendingOperationId":NSNull(),"targetDigest":NSNull(),"authGeneration":NSNull(),"targetDbUuid":NSNull()],"sourceEvidence":["kind":"verified_control_only"]]
  try CampaignControlV2Codec.validateRPC("recoverControl",full) // codec knows it
  do { _ = try channel.call("recoverControl",full); throw NSError(domain:"recoverControl sourceVerified executed",code:1) }
  catch CampaignFailure.code("Unsupported") {}
  guard gets == 0 && !channel.session.everAttached else { throw NSError(domain:"recoverControl sourceVerified opened storage",code:1) }
  print("PASS recoverControl pre-attach Unsupported, no store/root side effect")
}
// Each original-binding key (ledgerEpoch/processEpoch/rootId/producerCapability)
// must reject finish with CompletionMismatch and keep the root. Every attempt
// uses a fresh channel so no earlier candidate digest can mask the binding
// check; removing the 4-key check must fail these tests (mutation M4).
func v2FinishBindingMismatchChecks() throws {
  func attempt(_ key: String, _ mutate: (Row) -> Void) throws {
    let ledger = try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in})
    var gets = 0
    let channel = CampaignControlV2EngineChannel(provider:{ gets += 1; return ledger })
    let status = try channel.call("status",["protocol":2])
    let makeArgs: () throws -> Row = {
      ["protocol":2,"ledgerEpoch":status.s("ledgerEpoch"),"processEpoch":status.s("processEpoch"),"rootId":status.s("rootId"),"generation":status.n("generation"),"producer":"dartRoot","producerCapability":status.s("producerCapability"),"sessionId":channel.session.sessionId,"completionId":ccUUID(),"ownerRevision":1]
    }
    let mutated = try makeArgs(); mutate(mutated)
    do { _ = try channel.call("finishOwnedScope",mutated); throw NSError(domain:"mutated "+key+" finish accepted",code:1) }
    catch CampaignFailure.lifecycle("CompletionMismatch") {}
    guard try ledger.testState().row("request_root")!.count == 1 else { throw NSError(domain:"root lost after "+key+" mismatch",code:1) }
    // The rejection must not poison the session: a correct finish still closes.
    let reply = try channel.call("finishOwnedScope",try makeArgs())
    guard reply.s("disposition") == "OwnedScopeClosed", try ledger.testState().row("request_root")!.count == 0 else { throw NSError(domain:"recovery after "+key+" mismatch failed",code:1) }
  }
  try attempt("ledgerEpoch") { $0["ledgerEpoch"] = ccUUID() }
  try attempt("processEpoch") { $0["processEpoch"] = ccUUID() }
  try attempt("rootId") { $0["rootId"] = ccUUID() }
  try attempt("producerCapability") { $0["producerCapability"] = "mutated-capability" }
  print("PASS finishOwnedScope rejects per-key binding mismatch, root retained, recovery closes")
}

extension V2NativeBackend {
  func seedCapacity() throws {
    let source = owner()
    capacitySql = try V2FixtureSQL(path:root.appendingPathComponent("capacity.sqlite").path)
    capacityDriver = try source.command("enterOrCoalesceDriver",["dbUuid":ids.s("db")]).s("handle")
    _ = try source.command("enterUnit",["handle":capacityDriver])
    capacityChild = try source.command("reserveUnit",["dbUuid":ids.s("db"),"parentHandle":capacityDriver,"unit":"U-M2","covered":true]).s("handle")
    _ = try source.command("enterUnit",["handle":capacityChild])
    capacityPermit = try source.command("beginWrite",["handle":capacityChild,"dbUuid":ids.s("db")]).s("permitId")
    _ = try source.command("enterWrite",["permitId":capacityPermit])
    let extra = try source.command("reserveUnit",["dbUuid":ids.s("db"),"parentHandle":capacityDriver,"unit":"U-M2","covered":true]).s("handle")
    capacitySettle = try stage("end",["handle":extra])
    _ = try rpc("executeRequest",["handle":capacitySettle!])
    _ = try rpc("consumeRequest",["handle":capacitySettle!,"consumption":"cleanup_confirmed"])
    let state = try ledger.testState()
    let sample = state.row("request_receipt")!.row(attachment.id+":settle")!
    for _ in 0..<9999 {
      let id = ccUUID()
      state.row("request_root")![id] = Row(dictionary:["id":id,"generation":1])
      for lane in ["work","settle"] {
        let slot = id+":"+lane
        state.row("request_lane")![slot] = Row(dictionary:["id":slot,"acceptedThrough":1])
        // Full-capacity fixture: every reserved slot contains an actual-shaped
        // retained receipt. This seed does not alter capacity counters/checks.
        let receipt = try ccCopy(sample); receipt["rootId"] = id
        state.row("request_receipt")![slot] = receipt
      }
      for producer in ["dartRoot","nativeDispatcher"] {
        let slot = id+":"+producer
        state.row("request_ticket")![slot] = Row(dictionary:["id":slot,"work":Row(dictionary:["ordinal":0]),"settle":Row(dictionary:["ordinal":0])])
      }
    }
    try ledger.testSeed(state)
  }
}

// P2-1 A (regression: stays passing): dbResetObserved creates an internal
// stop that the production rechecks release without another owner, so the
// root closes. Adapted from the reviewer's rv_probe.swift. Kept out of the
// default bundle (run only via --p2-1-probe) since it advances the clock.
// Repairing this by forcing actualReleaseConfirmed to true is forbidden.
func v2DbResetBarrierOrphanProbe() throws {
  var clock: Int64 = 1000
  let ledger = try CampaignLedger(saved:nil,elapsed:{clock},ownerValid:{true},persist:{_ in})
  let a = try ledger.attach(), db = ccUUID(), sql = try V2FixtureSQL()
  let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  try c.bootstrap { _ = try sql.rowCount() }
  let driver = try c.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try c.command("enterUnit",["handle":driver])
  let observed = try c.command("dbResetObserved",["handle":driver,"observedDbUuid":ccUUID()])
  guard ["Reserved","Running","Revoking","Fenced","Ended","Stopped"].contains(observed.s("code")) else { throw NSError(domain:"dbResetObserved unexpected",code:1) }
  _ = try c.command("end",["handle":driver])
  clock += 40000 // expire the 30s barrier, then let another owner acquire
  let b = try c.command("acquireStop",["ownerId":"synthetic-second-owner","ttlMs":1000])
  _ = try c.command("releaseStop",["barrierId":b.s("barrierId"),"generation":b.n("generation"),"ownerId":"synthetic-second-owner"])
  try sql.close()
  let reply = try a.session.finish(v2CompletionArgs(ledger,a))
  guard reply.s("disposition") == "OwnedScopeClosed" else { throw NSError(domain:"unexpected disposition",code:1) }
  let state = try ledger.testState()
  guard (state.row("request_root")?.count ?? 0) == 0, (state.row("barrier")?.count ?? 0) == 0 else { throw NSError(domain:"root/barrier retained",code:1) }
  print("PASS dbResetObserved barrier collected, root closed")
}

// P2-1 case B (characterization — record Swift values even if they match the
// desired end state): normal owner A acquires, expiry passes, B acquires
// (retires A's stop), then A's late release with its original
// barrierId/ownerId/generation must record confirmation and answer Released,
// and both barriers must be collectable so both roots close.
func v2BarrierCaseBLateRelease() throws {
  var clock: Int64 = 1000
  let ledger = try CampaignLedger(saved:nil,elapsed:{clock},ownerValid:{true},persist:{_ in})
  let attachA = try ledger.attach(), attachB = try ledger.attach(), db = ccUUID()
  let clientA = V2OwnedClient(ledger:ledger,attachment:attachA,db:db)
  let clientB = V2OwnedClient(ledger:ledger,attachment:attachB,db:db)
  let sql = try V2FixtureSQL()
  try clientA.bootstrap { _ = try sql.rowCount() }
  try sql.close()
  let a = try clientA.command("acquireStop",["ownerId":"owner-a","ttlMs":1000])
  guard a.s("code") == "Held", try ledger.testState().row("barrier")?.count == 1 else { throw NSError(domain:"A acquire failed",code:1) }
  clock += 2000 // expire A's stop; no other owner present yet
  let b = try clientB.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
  guard b.s("code") == "Held" else { throw NSError(domain:"B acquire failed",code:1) }
  var states: [String:String] = [:], confirmed: [String:Bool] = [:]
  for row in (try ledger.testState()).row("barrier")?.allValues as? [Row] ?? [] {
    states[row.s("ownerId")] = row.s("state"); confirmed[row.s("ownerId")] = row.b("actualReleaseConfirmed")
  }
  print("barrier states after B acquire:",states,"confirmed:",confirmed)
  guard states["owner-a"] == "Released", confirmed["owner-a"] == false else { throw NSError(domain:"A stop not retired",code:1) }
  // A's late release with its original ids must confirm and answer Released.
  let late = try clientA.command("releaseStop",["barrierId":a.s("barrierId"),"generation":a.n("generation"),"ownerId":"owner-a"])
  guard late.s("code") == "Released" else { throw NSError(domain:"A late release not Released: "+late.s("code"),code:1) }
  _ = try clientB.command("releaseStop",["barrierId":b.s("barrierId"),"generation":b.n("generation"),"ownerId":"owner-b"])
  let replyA = try attachA.session.finish(v2CompletionArgs(ledger,attachA))
  let replyB = try attachB.session.finish(v2CompletionArgs(ledger,attachB))
  guard replyA.s("disposition") == "OwnedScopeClosed", replyB.s("disposition") == "OwnedScopeClosed" else { throw NSError(domain:"roots did not close",code:1) }
  let state = try ledger.testState()
  guard (state.row("barrier")?.count ?? -1) == 0, (state.row("request_root")?.count ?? -1) == 0 else { throw NSError(domain:"barrier/root retained",code:1) }
  print("PASS B late release confirms Released, both barriers/roots collected")
}

// P2-1 case C (regression: stays passing): A driver Running, B acquires (A
// Fenced), A reports DB loss with its original handle (observedDbUuid null).
// The valid mismatch reaches the DB fence even though the participant is
// Fenced: resetState InProgress and no new general grant afterwards.
// Repairing this by forcing reset Ready or Ended mapping is forbidden.
func v2BarrierCaseCFencedObserved() throws {
  let clock: Int64 = 1000
  let ledger = try CampaignLedger(saved:nil,elapsed:{clock},ownerValid:{true},persist:{_ in})
  let attachA = try ledger.attach(), attachB = try ledger.attach(), db = ccUUID(), sql = try V2FixtureSQL()
  let clientA = V2OwnedClient(ledger:ledger,attachment:attachA,db:db)
  let clientB = V2OwnedClient(ledger:ledger,attachment:attachB,db:db)
  try clientA.bootstrap { _ = try sql.rowCount() }
  let driver = try clientA.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
  _ = try clientA.command("enterUnit",["handle":driver])
  let held = try clientB.command("acquireStop",["ownerId":"owner-b","ttlMs":30000])
  guard held.s("code") == "Held" else { throw NSError(domain:"B acquire failed",code:1) }
  let observed = try clientA.command("dbResetObserved",["handle":driver,"observedDbUuid":NSNull()])
  print("observed response:",observed.s("code"),"resetState:",try ledger.testState().row("control")!.s("resetState"))
  guard try ledger.testState().row("control")!.s("resetState") == "InProgress" else { throw NSError(domain:"fenced mismatch left resetState Ready",code:1) }
  _ = try clientB.command("releaseStop",["barrierId":held.s("barrierId"),"generation":held.n("generation"),"ownerId":"owner-b"])
  try sql.close()
  let fresh = V2OwnedClient(ledger:ledger,attachment:try ledger.attach(),db:db)
  do {
    _ = try fresh.command("enterOrCoalesceDriver",["dbUuid":db])
    throw NSError(domain:"new general grant after unrecovered DB loss",code:1)
  } catch CampaignFailure.code("StorageWait") {}
  print("PASS C fenced mismatch fenced the DB, no new general grant")
}
#endif
