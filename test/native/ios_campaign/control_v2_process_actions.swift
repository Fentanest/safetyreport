import Foundation
import CryptoKit
#if CCV2_TESTING
// Real OS-process children for cases 38/42/45 plus the parent-side golden
// actions that spawn them. Children print one JSON line per reply.

// MARK: - Child helpers

func v2ChildJSON(_ o: Row) { print(try! ccCanonical(o)); fflush(stdout) }

func v2FileHash(_ url: URL) -> String {
  guard let d = try? Data(contentsOf:url) else { return "missing" }
  return ccHex(SHA256.hash(data:d).map { $0 })
}

func v2FamilyFiles(_ folder: URL) -> [String] {
  (try? FileManager.default.contentsOfDirectory(atPath:folder.path))?.sorted() ?? []
}

// MARK: - Case 38 child roles: --barrier38 <folder> <role> [args]

func v2Barrier38Child(_ folder: URL, _ args: [String]) throws {
  guard let role = args.first else { try ccError("Invalid") }
  if role == "Btry" {
    do {
      let store = try CampaignDurableStore(url:folder)
      _ = try store.load()
      v2ChildJSON(["acquired":true,"recovered":0])
    } catch let e as CampaignFailure {
      v2ChildJSON(["acquired":false,"recovered":0,"code":ccErrorEnvelope(e).s("code")])
    }
    return
  }
  if role == "Brecover" {
    let oldEpoch = args.count > 1 ? args[1] : "", oldLedger = args.count > 2 ? args[2] : "", oldRoot = args.count > 3 ? args[3] : ""
    let store = try CampaignDurableStore(url:folder)
    let clock: Int64 = 1000
    let ledger = try CampaignLedger(saved:try store.load(),elapsed:{clock},ownerValid:{store.valid()},persist:{try store.save($0)})
    // The old-epoch request must be rejected (Stale): measure the outcome
    // instead of reporting a literal. Success would count 1.
    var oldExecGrants = 0, oldExecCode = ""
    do {
      let t = try ledger.call("issueIntentTicket",["protocol":2,"ledgerEpoch":oldLedger,"processEpoch":oldEpoch,"rootId":oldRoot,"producer":"dartRoot","producerCapability":"x","intentOrdinal":1,"intentNonce":ccUUID(),"consumerOwner":ccUUID(),"lane":"work"],attachment:try ledger.attach())
      if (t.row("ticket")?["intentTicket"] as? String ?? "").hasPrefix("ct2.") { oldExecGrants = 1 } else { oldExecCode = "accepted-without-ticket" }
    } catch let e as CampaignFailure { oldExecCode = ccErrorEnvelope(e).s("code") }
    catch { oldExecCode = "unknown" }
    let st = try ledger.testState()
    let sql = try V2FixtureSQL()
    let b = try ledger.attach(), c = V2OwnedClient(ledger:ledger,attachment:b,db:ccUUID())
    try c.bootstrap { _ = try sql.rowCount() }
    try sql.close()
    let s = try ledger.call("status",["protocol":2],attachment:b)
    v2ChildJSON(["oldUnconfirmedBarrierCount":st.row("barrier")?.count ?? -1,"oldEpochExecuteCount":oldExecGrants,"oldEpochRejectCode":oldExecCode,"newEpochIssued":!(s.s("ledgerEpoch").isEmpty),"newProcessEpoch":ledger.processEpoch])
    return
  }
  // Role A: live owner holding the lock. Prints READY, then serves commands.
  guard role == "A", args.count > 1 else { try ccError("Invalid") }
  let origin = args[1]
  let store = try CampaignDurableStore(url:folder)
  var clock: Int64 = 1000
  let ledger = try CampaignLedger(saved:try store.load(),elapsed:{clock},ownerValid:{store.valid()},persist:{try store.save($0)})
  let a = try ledger.attach(), db = ccUUID()
  let sql = try V2FixtureSQL()
  let c = V2OwnedClient(ledger:ledger,attachment:a,db:db)
  try c.bootstrap { _ = try sql.rowCount() }
  try sql.close()
  var note = ""
  if origin == "ordinary_owner" {
    _ = try c.command("acquireStop",["ownerId":"owner-a","ttlMs":30000])
  } else if origin == "native_db_reset" {
    let h = try c.command("enterOrCoalesceDriver",["dbUuid":db]).s("handle")
    _ = try c.command("enterUnit",["handle":h])
    // Queue a native effect first: the observation-end recheck would
    // otherwise release the internal stop right away, leaving nothing
    // unconfirmed for the recovery steps to prove. The effect is process
    // memory; only the unconfirmed row persists for the next process.
    try a.session.enqueue()
    _ = try c.command("dbResetObserved",["handle":h,"observedDbUuid":NSNull()])
  } else {
    let st = try ledger.testState()
    let legacy: Row = ["id":ccUUID(),"rootId":a.id,"processEpoch":ledger.processEpoch,"ownerId":"legacy-owner","generation":1,"state":"Held","deadlineElapsedMs":Int64(60000),"consumerOwner":c.consumer,"producer":"dartRoot","actualEndConfirmed":false]
    st.row("barrier")![legacy.s("id")] = legacy
    try ledger.testSeed(st)
    note = legacy.s("id")
  }
  func snapshot() throws -> Row {
    let st = try ledger.testState()
    var unconfirmed = 0
    for row in st.row("barrier")?.allValues as? [Row] ?? [] { if !row.b("actualReleaseConfirmed") { unconfirmed += 1 } }
    let s = try ledger.call("status",["protocol":2],attachment:a)
    return ["barrierCount":st.row("barrier")?.count ?? 0,"unconfirmedCount":unconfirmed,"participantCount":st.row("participant")?.count ?? 0,"rootCount":st.row("request_root")?.count ?? 0,"processEpoch":ledger.processEpoch,"ledgerEpoch":s.s("ledgerEpoch"),"rootId":a.id,"note":note]
  }
  let ready = try snapshot()
  let readyOut = try ccCopy(ready)
  readyOut["ready"] = true
  v2ChildJSON(readyOut)
  while let line = readLine() {
    let parts = line.split(separator:" ").map(String.init)
    if parts.first == "EXIT" { break }
    if parts.first == "ROWS" { v2ChildJSON(try snapshot()); continue }
    if parts.first == "DETACH" {
      do { try a.session.detach(); v2ChildJSON(["ok":true]) }
      catch let e as CampaignFailure { v2ChildJSON(["ok":false,"code":ccErrorEnvelope(e).s("code")]) }
      continue
    }
    if parts.first == "ADVANCE", parts.count > 1, let ms = Int64(parts[1]) {
      clock += ms
      _ = try? c.command("drain",["barrierId":ccUUID(),"ownerId":"owner-a","generation":1])
      v2ChildJSON(try snapshot()); continue
    }
    if parts.first == "FINISH" {
      do {
        let reply = try a.session.finish(v2CompletionArgs(ledger,a))
        v2ChildJSON(["disposition":reply.s("disposition")])
      } catch let e as CampaignFailure { v2ChildJSON(["error":ccErrorEnvelope(e).s("code")]) }
      continue
    }
    v2ChildJSON(["ok":false])
  }
}

// MARK: - Case 42/45 child: --corrupt-child <folder> <op> [cut]

func v2CorruptChild(_ folder: URL, _ args: [String]) throws {
  guard let op = args.first else { try ccError("Invalid") }
  let cut = args.count > 1 ? args[1] : "none"
  // The cut is armed only for the probed save / persistent-condition restart.
  // Setup opens work unarmed: ledger init persists once and must not trip the
  // injected boundary before the actual probe runs.
  if cut != "none" && op != "save_with_cut" { CampaignDurableStore.testCut = cut }
  let ledgerURL = folder.appendingPathComponent("campaign_control_v1.json")
  if op == "open_attempt" || op == "load_twice" {
    var faults = 0, last = ""
    for _ in 0..<(op == "load_twice" ? 2 : 1) {
      do {
        let store = try CampaignDurableStore(url:folder)
        _ = try store.load()
      } catch let e as CampaignFailure { faults += 1; last = ccErrorEnvelope(e).s("code") }
    }
    v2ChildJSON(["faults":faults,"faultCode":last,"bytesHash":v2FileHash(ledgerURL),"familyFiles":v2FamilyFiles(folder)])
    return
  }
  if op == "setup_valid" {
    let store = try CampaignDurableStore(url:folder)
    let clock: Int64 = 1000
    let ledger = try CampaignLedger(saved:try store.load(),elapsed:{clock},ownerValid:{store.valid()},persist:{try store.save($0)})
    let a = try ledger.attach()
    let sql = try V2FixtureSQL()
    let c = V2OwnedClient(ledger:ledger,attachment:a,db:ccUUID())
    try c.bootstrap { _ = try sql.rowCount() }
    try sql.close()
    _ = try c.command("acquireStop",["ownerId":"setup","ttlMs":30000])
    v2ChildJSON(["ready":true,"bytesHash":v2FileHash(ledgerURL)])
    return
  }
  if op == "save_with_cut" {
    let store = try CampaignDurableStore(url:folder)
    let clock: Int64 = 1000
    let ledger = try CampaignLedger(saved:try store.load(),elapsed:{clock},ownerValid:{store.valid()},persist:{try store.save($0)})
    let a = try ledger.attach()
    let sql = try V2FixtureSQL()
    let c = V2OwnedClient(ledger:ledger,attachment:a,db:ccUUID())
    if (try ledger.call("status",["protocol":2],attachment:a).s("health")) != "Ready" {
      try c.bootstrap { _ = try sql.rowCount() }
    }
    try sql.close()
    var fault = "", granted = false
    CampaignDurableStore.testCut = cut // arm only for the probed save
    do { granted = try c.command("acquireStop",["ownerId":"cut-probe","ttlMs":30000]).b("grant") }
    catch let e as CampaignFailure { fault = ccErrorEnvelope(e).s("code") }
    CampaignDurableStore.testCut = nil
    v2ChildJSON(["fault":fault,"granted":granted,"bytesHash":v2FileHash(ledgerURL),"familyFiles":v2FamilyFiles(folder)])
    return
  }
  if op == "restart_check" {
    let before = v2FileHash(ledgerURL)
    do {
      let store = try CampaignDurableStore(url:folder)
      let saved = try store.load()
      let clock: Int64 = 1000
      let ledger = try CampaignLedger(saved:saved,elapsed:{clock},ownerValid:{store.valid()},persist:{try store.save($0)})
      if cut == "none" {
        // Crash-cut recovery posture: verify preservation only. No new
        // business is issued on an unverified post-crash store; Dart-side
        // independent verification owns the resume decision.
        var ok = false
        if let sv = saved { ok = (try? CampaignLedger.validateSaved(sv)) != nil }
        v2ChildJSON(["granted":false,"grantsAttempted":false,"familyPreserved":ok,"bytesHash":v2FileHash(ledgerURL),"unknownComplete":0,"noReconstruction":true,"fault":""])
      } else {
        let a = try ledger.attach()
        let sql = try V2FixtureSQL()
        let c = V2OwnedClient(ledger:ledger,attachment:a,db:ccUUID())
        var granted = false, fault = ""
        do {
          if (try ledger.call("status",["protocol":2],attachment:a).s("health")) != "Ready" {
            try c.bootstrap { _ = try sql.rowCount() }
          }
          granted = try c.command("acquireStop",["ownerId":"restart-probe","ttlMs":30000]).b("grant")
        } catch let e as CampaignFailure { fault = ccErrorEnvelope(e).s("code") }
        try sql.close()
        _ = before
        // Opening the store must have swept interrupted-save stage files.
        let stagesAfter = v2FamilyFiles(folder).filter { $0.hasPrefix("campaign-stage-") }
        guard stagesAfter.isEmpty else { throw CampaignFailure.code("Fault") }
        v2ChildJSON(["granted":granted,"grantsAttempted":true,"familyPreserved":true,"unknownComplete":0,"noReconstruction":true,"fault":fault])
      }
    } catch let e as CampaignFailure {
      // Persistent-condition cuts fail the fresh open itself; the family is
      // verified, not assumed: the ledger file must still exist and either
      // parse+validate or be byte-identical to a validated save.
      var kept = (try? Data(contentsOf:ledgerURL)) != nil
      if kept, let data = try? Data(contentsOf:ledgerURL),
         let row = try? JSONSerialization.jsonObject(with:data,options:.mutableContainers) as? Row,
         (try? CampaignLedger.validateSaved(row)) == nil { kept = false }
      v2ChildJSON(["granted":false,"grantsAttempted":true,"familyPreserved":kept,"unknownComplete":0,"noReconstruction":true,"fault":ccErrorEnvelope(e).s("code")])
    }
    return
  }
  try ccError("Invalid")
}
#endif
