import Foundation
#if CCV2_TESTING
func v2ResourceChecks() throws {
  let ledger = try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in})
  let a = try ledger.attach(), db = ccUUID(), sql = try V2FixtureSQL()
  let original = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  try original.bootstrap { _ = try sql.rowCount() }
  let b = try original.command("acquireStop",["ownerId":"synthetic-native-protection","ttlMs":1000])
  let owned: Row = ["barrierId":b.s("barrierId"),"generation":b.n("generation"),"ownerId":"synthetic-native-protection"]
  guard try original.command("drain",owned).s("code") == "Drained" else { throw NSError(domain:"protection did not drain",code:1) }
  let p = try ccCopy(owned); p["dbUuid"] = db; p["kind"] = "community_prepare"
  let permit = try original.command("beginProtected",p).s("permitId")
  let enter = try original.stage("enterProtected",["permitId":permit])
  let fresh = try original.rpc("executeRequest",["handle":enter]).row("reply")!.row("result")!
  let replay = try original.rpc("executeRequest",["handle":enter]).row("reply")!.row("result")!
  guard fresh.b("grant"), !fresh.b("replayed"), !replay.b("grant"), replay.b("replayed") else { throw NSError(domain:"fresh/replayed native grant transferred",code:1) }
  try original.confirm(enter,consumption:"fresh_enter_owned")
  let foreign = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  let h = try foreign.stage("closeProtected",["permitId":permit])
  do { _ = try foreign.rpc("executeRequest",["handle":h]); throw NSError(domain:"foreign consumer closed permit",code:1) }
  catch CampaignFailure.code("IntentOwnerMismatch") {}
  _ = try foreign.rpc("cancelUnaccepted",["handle":h]); try foreign.confirm(h,consumption:"observed")
  try sql.commitWrite() // local actual work under the original protected permit
  guard try original.command("closeProtected",["permitId":permit]).s("code") == "Closed" else { throw NSError(domain:"original close failed",code:1) }
  guard try original.command("releaseStop",owned).s("code") == "Released" else { throw NSError(domain:"original release failed",code:1) }
  try sql.close()
  let completion = try v2CompletionArgs(ledger,a)
  _ = try a.session.finish(completion)
  let state = try ledger.testState()
  guard ["request_root","request_ticket","request_lane","participant","permit","barrier","request_head","request_receipt"].allSatisfy({ state.row($0)?.count == 0 }) else { throw NSError(domain:"protected root leaked",code:1) }
  print("PASS native protected auth/drain/real SQLite/original consumer close/release/complete zero")
  try v2CapacityWaitChecks()

func v2CapacityWaitChecks() throws {
  // capacityWait is recomputed from current table counts on every call
  // (CampaignLedger.capacityWait). These assertions pin that: true at each
  // limit, false again after the rows are gone (what ACK/GC leaves behind).
  let ledger = try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in})
  let a = try ledger.attach(), db = ccUUID()
  let client = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  // Make status readable: same Ready health + bound DB the backend seed uses.
  var state = try ledger.testState()
  state.row("control")!["health"] = "Ready"; state.row("control")!["boundDbUuid"] = db
  try ledger.testSeed(state)
  func requireCapacity(_ expected: Bool, _ label: String) throws {
    guard ledger.testCapacityWait() == expected else { throw NSError(domain:"capacityWait "+label,code:1) }
    guard try client.rpc("status",["protocol":2]).b("capacityWait") == expected else { throw NSError(domain:"status capacityWait "+label,code:1) }
  }
  try requireCapacity(false,"empty")
  // Root limit: 10000 rows (owned root + seeded filler).
  state = try ledger.testState()
  let roots = state.row("request_root")!
  for _ in roots.count..<10000 {
    let id = ccUUID()
    roots[id] = Row(dictionary:["id":id,"generation":1])
  }
  try ledger.testSeed(state)
  try requireCapacity(true,"10000 roots")
  // Drain back to the single owned root.
  state = try ledger.testState()
  for key in state.row("request_root")!.allKeys {
    guard let id = key as? String, id != a.id else { continue }
    state.row("request_root")!.removeObject(forKey:id)
  }
  try ledger.testSeed(state)
  try requireCapacity(false,"roots drained")
  // Resource limit: 20000 participants.
  state = try ledger.testState()
  let participants = state.row("participant")!
  for i in 0..<20000 {
    let id = "capacity-participant-\(i)"
    participants[id] = Row(dictionary:["id":id,"state":"Ended","covered":true,"actualEndConfirmed":true])
  }
  try ledger.testSeed(state)
  try requireCapacity(true,"20000 participants")
  state = try ledger.testState()
  state.row("participant")!.removeAllObjects()
  try ledger.testSeed(state)
  try requireCapacity(false,"participants drained")
  print("PASS capacityWait true at 10000 roots / 20000 participants, false after drain")
  try v2PutAndRpcByteLimitChecks()
}

func v2PutAndRpcByteLimitChecks() throws {
  // put() per-table byte budgets (CampaignLedger.put): request_root and
  // request_ticket 4096, new participant/permit/barrier 12288, everything
  // else 16384. Contract x-rules rowByteLimit is 16384 flat, so put is
  // equal-or-stricter; these tests pin the actual budgets in canonical
  // UTF-8 bytes (multibyte included). Contract differences are reported in
  // the status file, never silently widened here.
  let ledger = try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in})
  func exactRow(id: String, bytes: Int) throws -> Row {
    let row: Row = ["id":id,"padding":""]
    let need = bytes - (try ccCanonical(row).utf8.count)
    row["padding"] = String(repeating:"가",count:need/3) + String(repeating:"a",count:need%3)
    guard try ccCanonical(row).utf8.count == bytes else { throw NSError(domain:"test sizing failed",code:1) }
    return row
  }
  func requirePut(_ table: String, _ id: String, _ bytes: Int, _ ok: Bool) throws {
    do {
      try ledger.testPutRow(table,id,try exactRow(id: id,bytes: bytes))
      guard ok else { throw NSError(domain:"over-budget \(table) row accepted",code:1) }
    } catch CampaignFailure.code("CapacityWait") {
      guard !ok else { throw NSError(domain:"in-budget \(table) row rejected",code:1) }
    }
  }
  try requirePut("request_root","root-a",4096,true)
  try requirePut("request_root","root-b",4097,false)
  try requirePut("request_ticket","ticket-a",4096,true)
  try requirePut("request_ticket","ticket-b",4097,false)
  for table in ["participant","permit","barrier"] {
    try requirePut(table,table+"-new",12288,true)
    try requirePut(table,table+"-over",12289,false)
  }
  // Existing participant/permit/barrier rows use the 16384 budget.
  try ledger.testPutRow("participant","existing",try exactRow(id:"existing",bytes:100))
  try requirePut("participant","existing",16384,true)
  try requirePut("participant","existing-over",16385,false)
  try requirePut("request_head","head-a",16384,true)
  try requirePut("request_head","head-b",16385,false)
  try requirePut("request_receipt","receipt-a",16384,true)
  try requirePut("request_receipt","receipt-b",16385,false)
  print("PASS put per-table byte budgets (4096 / 12288 / 16384, UTF-8)")

  // validateRPC 16384-byte ceiling with Korean content: schema-valid
  // stageRequest args where the boundary can only be measured in UTF-8
  // bytes (500 Korean chars = 1500 bytes in producerCapability).
  func stageArgs(padding: Int) -> Row {
    let ticket: Row = ["protocol":2,"ledgerEpoch":ccUUID(),"processEpoch":ccUUID(),"rootId":ccUUID(),"producer":"dartRoot","producerCapability":String(repeating:"가",count:500),"intentOrdinal":1,"intentNonce":ccUUID(),"consumerOwner":ccUUID(),"lane":"work","intentTicket":"ct2."+String(repeating:"A",count:padding)+"."+String(repeating:"a",count:64)]
    return ["ticket":ticket,"expectedNext":1,"command":Row(dictionary:["businessMethod":"beginBootstrap","payload":Row()])]
  }
  let unit = try ccCanonical(stageArgs(padding:1)).utf8.count
  let atLimit = stageArgs(padding:1+(16384-unit))
  guard try ccCanonical(atLimit).utf8.count == 16384 else { throw NSError(domain:"rpc sizing failed",code:1) }
  try CampaignControlV2Codec.validateRPC("stageRequest",atLimit)
  let overLimit = stageArgs(padding:1+(16385-unit))
  do { try CampaignControlV2Codec.validateRPC("stageRequest",overLimit); throw NSError(domain:"16385-byte RPC accepted",code:1) }
  catch CampaignFailure.code("CapacityWait") {}
  print("PASS RPC 16384 accepted / 16385 CapacityWait with Korean content")
}

  // Storage-row byte limits are measured in canonical UTF-8, including multibyte.
  let test = try CampaignLedger(saved:nil,elapsed:{1000},ownerValid:{true},persist:{_ in})
  let image = try test.testState(), row: Row = ["id":"synthetic","padding":""]
  let overhead = try ccCanonical(row).utf8.count
  let remaining = 16384-overhead
  row["padding"] = String(repeating:"가",count:remaining/3)+String(repeating:"a",count:remaining%3)
  image.row("request_receipt")!["synthetic"] = row
  try CampaignLedger.validateSaved(image)
  row["padding"] = row.s("padding")+"a"
  do { try CampaignLedger.validateSaved(image); throw NSError(domain:"16385 byte row accepted",code:1) }
  catch CampaignFailure.code("Fault") {}
  print("PASS canonical row bytes 16384 accepted / 16385 rejected")
}
#endif
