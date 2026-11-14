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
