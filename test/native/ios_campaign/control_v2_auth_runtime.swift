import Foundation
import SQLite3

#if CCV2_TESTING
/// Real local SQL, never app data or a substitute for Dart's AuthCommitFence.
final class V2FixtureSQL {
  private var db: OpaquePointer?
  private(set) var commits = 0
  init(path: String = ":memory:") throws {
    guard sqlite3_open(path,&db) == SQLITE_OK else { throw CampaignFailure.code("Fault") }
    try sql("CREATE TABLE IF NOT EXISTS native_fixture_writes (id INTEGER PRIMARY KEY, value TEXT NOT NULL)")
  }
  private func sql(_ text: String) throws {
    guard sqlite3_exec(db,text,nil,nil,nil) == SQLITE_OK else { throw CampaignFailure.code("Fault") }
  }
  func commitWrite() throws {
    try sql("BEGIN IMMEDIATE")
    do { try sql("INSERT INTO native_fixture_writes(value) VALUES ('owned synthetic native test')"); try sql("COMMIT"); commits += 1 }
    catch { _ = sqlite3_exec(db,"ROLLBACK",nil,nil,nil); throw error }
  }
  func rowCount() throws -> Int {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db,"SELECT count(*) FROM native_fixture_writes",-1,&stmt,nil) == SQLITE_OK else { throw CampaignFailure.code("Fault") }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { throw CampaignFailure.code("Fault") }
    return Int(sqlite3_column_int64(stmt,0))
  }
  func close() throws {
    guard sqlite3_close(db) == SQLITE_OK else { throw CampaignFailure.code("Fault") }; db = nil
  }
  deinit { if let db = db { sqlite3_close(db) } }
}

/// Actor for native fixtures. Owns one real attachment and one original consumer;
/// no expected projection enters this object. Each helper uses the actual codec,
/// ledger transaction, consumer and ACK path. Source futures belong to the caller.
final class V2OwnedClient {
  let ledger: CampaignLedger
  let attachment: CampaignControlV2Attachment
  let consumer: String
  let db: String
  private(set) var completed = 0
  var producer = "dartRoot"
  init(ledger: CampaignLedger, attachment: CampaignControlV2Attachment, db: String, consumer: String = ccUUID()) {
    self.ledger = ledger; self.attachment = attachment; self.db = db; self.consumer = consumer
  }
  func rpc(_ m: String, _ args: Row) throws -> Row { try ledger.call(m,args,attachment:attachment) }
  func stage(_ m: String, _ p: Row) throws -> Row {
    let status = try rpc("status",["protocol":2])
    let lane = CampaignControlV2Codec.businessMethods[m]!["lane"] as! String
    let issuer = try ledger.testState().row("request_ticket")!.row(attachment.id+":"+producer)!.row(lane)!
    let t: Row
    if issuer.s("state") == "unassigned", let ticket = issuer.row("ticket"), ticket.s("consumerOwner") == consumer { t = try ccCopy(ticket) }
    else {
      t = try rpc("issueIntentTicket",["protocol":2,"ledgerEpoch":status.s("ledgerEpoch"),"processEpoch":status.s("processEpoch"),"rootId":attachment.id,"producer":producer,"producerCapability":attachment.capability(producer),"intentOrdinal":status.row("nextIntentOrdinal")!.n(lane),"intentNonce":ccUUID(),"consumerOwner":consumer,"lane":lane]).row("ticket")!
    }
    return try rpc("stageRequest",["ticket":t,"expectedNext":status.row("lanes")!.row(lane)!.n("nextSeq"),"command":Row(dictionary:["businessMethod":m,"payload":p])]).row("handle")!
  }
  func confirm(_ h: Row, consumption: String) throws {
    _ = try rpc("consumeRequest",["handle":h,"consumption":consumption])
    let ack = try rpc("ackRequest",["handle":h]); precondition(ack.s("disposition") == "Acked" || ack.s("disposition") == "AlreadyAcked")
  }
  func command(_ m: String, _ p: Row) throws -> Row {
    let h = try stage(m,p), r = try rpc("executeRequest",["handle":h]).row("reply")!.row("result")!
    let consumption: String
    if m == "beginBootstrap" && r.s("code") == "Granted" { consumption = "bootstrap_owned" }
    else if ["enterOrCoalesceDriver","reserveUnit","beginWrite","beginProtected"].contains(m) && ["Reserved","Granted"].contains(r.s("code")) { consumption = "reservation_owned" }
    else if r.b("grant") { consumption = "fresh_enter_owned" }
    else if ["Ended","Closed","Released"].contains(r.s("code")) { consumption = "cleanup_confirmed" }
    else { consumption = "observed" }
    try confirm(h,consumption:consumption); completed += 1; return r
  }
  func bootstrap(verify: () throws -> Void) throws {
    if try rpc("status",["protocol":2]).s("health") == "Ready" { return }
    let b = try command("beginBootstrap",[:])
    try verify() // actual local validation finishes before Ready
    _ = try command("bootstrapDbVerified",["capability":b.s("capability"),"dbUuid":db])
    _ = try command("bootstrapActualEnd",["capability":b.s("capability")])
  }
  func cycle(_ sql: V2FixtureSQL) throws {
    let driver = try command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
    try require(command("enterUnit",["handle":driver]).b("grant"))
    let child = try command("reserveUnit",["dbUuid":db,"parentHandle":driver,"unit":"U-M2","covered":true]).s("handle")
    try require(command("enterUnit",["handle":child]).b("grant"))
    let permit = try command("beginWrite",["handle":child,"dbUuid":db]).s("permitId")
    try require(command("enterWrite",["permitId":permit]).b("grant"))
    try sql.commitWrite() // actual completion before the owned actualTxnEnd
    try require(command("actualTxnEnd",["permitId":permit]).s("code") == "Closed")
    try require(command("end",["handle":child]).s("code") == "Ended")
    try require(command("finishDriverWithoutPlan",["handle":driver,"resourcesEnded":true,"outcome":"yield"]).s("code") == "Ended")
  }
  private func require(_ value: Bool) throws {
    if !value { throw NSError(domain:"native owned source result mismatch",code:1) }
  }
}

func v2RunAuthWriteCycles(_ cycles: Int) throws -> Row {
  // Atomic serialized in-memory control image + real SQLite. Checked S1 file
  // replacement/process restart are separate durable suites, not claimed here.
  var image = Data()
  let ledger = try CampaignLedger(saved:nil,elapsed:{1000000},ownerValid:{true},persist:{ image = try JSONSerialization.data(withJSONObject:$0) })
  let client = V2OwnedClient(ledger:ledger,attachment:try ledger.attach(),db:ccUUID())
  var sql: V2FixtureSQL!
  try client.bootstrap { sql = try V2FixtureSQL(); _ = try sql.rowCount() }; let start = client.completed
  for i in 1...cycles {
    try autoreleasepool { try client.cycle(sql) }
    if i % 1000 == 0 {
      let state = try ledger.testState()
      precondition((state.row("participant")?.count ?? 0) == 0 && (state.row("permit")?.count ?? 0) == 0)
      fputs("PROGRESS native auth-write cycles=\(i) controls=\(client.completed-start) rows=\(state.row("request_root")!.count) image_bytes=\(image.count)\n",stderr)
    }
  }
  let state = try ledger.testState(), rows = try sql.rowCount(); precondition(rows == cycles && sql.commits == cycles)
  try sql.close()
  return ["completedControlResults":client.completed-start,"actualSqlCommits":rows,"receiptCount":state.row("request_receipt")?.count ?? 0,"headCount":state.row("request_head")?.count ?? 0,"participantCount":state.row("participant")?.count ?? 0,"permitCount":state.row("permit")?.count ?? 0,"barrierCount":state.row("barrier")?.count ?? 0,"evaluationEventCount":state.row("evaluation_event")?.count ?? 0,"rootCount":state.row("request_root")?.count ?? 0,"producerRowCount":state.row("request_ticket")?.count ?? 0]
}
func v2RunShortRoots(_ count: Int) throws -> Row {
  let ledger = try CampaignLedger(saved:nil,elapsed:{1000000},ownerValid:{true},persist:{_ in})
  let initialRoots = try ledger.testState().row("request_root")!.count
  let db = ccUUID()
  var sql: V2FixtureSQL!
  for _ in 0..<count {
    try autoreleasepool {
      let a = try ledger.attach(), owner = V2OwnedClient(ledger:ledger,attachment:a,db:db)
      sql = try V2FixtureSQL()
      try owner.bootstrap { _ = try sql.rowCount() }; try owner.cycle(sql)
      try sql.close()
      let notice = try v2CompletionArgs(ledger,a)
      let reply = try a.session.finish(notice); precondition(reply.s("disposition") == "OwnedScopeClosed" && a.closed)
    }
  }
  let state = try ledger.testState()
  return ["engineRootsAfter":state.row("request_root")?.count ?? 0,"pendingOwnerCount":(state.row("participant")?.count ?? 0)+(state.row("permit")?.count ?? 0)+(state.row("barrier")?.count ?? 0),"pendingCleanupCount":(state.row("request_head")?.count ?? 0)+(state.row("request_receipt")?.count ?? 0),"fixedCampaignRoots":initialRoots]
}
func v2CompletionArgs(_ ledger: CampaignLedger, _ a: CampaignControlV2Attachment) throws -> Row {
  let s = try ledger.call("status",["protocol":2],attachment:a)
  return ["protocol":2,"ledgerEpoch":s.s("ledgerEpoch"),"processEpoch":s.s("processEpoch"),"rootId":a.id,"generation":a.generation,"producer":"dartRoot","producerCapability":a.dartCapability,"sessionId":a.session.sessionId,"completionId":ccUUID(),"ownerRevision":1]
}
#endif
