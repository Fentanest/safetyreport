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
  print("PASS native session/status, pending effect+queue, source notice, cached lost-ACK replay, mismatch, no resurrection, unused-no-get")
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
#endif
