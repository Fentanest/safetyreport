import Foundation
import CryptoKit
import Darwin

// Test-only seeded snapshots materialize native storage rows. Commands below
// always execute the production ledger, codec and checked durable store.
#if CCV2_TESTING
final class V2NativeBackend {
  let root: URL
  let vectors: [String:Any]
  let ids: Row
  let store: CampaignDurableStore
  var ledger: CampaignLedger
  var attachment: CampaignControlV2Attachment
  var last: Row = [:]
  var dropReply = false
  var deliveredReplies = 0
  var lostReplies = 0
  var busyOwner: V2OwnedClient?
  var capacityPermit = "", capacityChild = "", capacityDriver = ""
  var capacityWork: Row?, capacitySettle: Row?
  var capacitySql: V2FixtureSQL?
  var barrierAWorlds: [V2BarrierAWorld] = []
  init(root: URL, repo: URL) throws {
    self.root = root; vectors = try controlV2Assets(repo,"golden-transitions.json")
    ids = Row(dictionary:vectors["ids"] as! [String:Any])
    let first = !FileManager.default.fileExists(atPath:root.appendingPathComponent("campaign_control_v1.json").path)
    store = try CampaignDurableStore(url:root)
    let storage = store
    ledger = try CampaignLedger(saved:storage.load(),processEpoch:first ? ids.s("process") : ccUUID(),elapsed:{1000000},ownerValid:{storage.valid()},persist:{try storage.save($0)})
    let hex = vectors["syntheticHmacKeyHex"] as! String
    let bytes = stride(from:0,to:hex.count,by:2).map { n -> UInt8 in
      let a = hex.index(hex.startIndex,offsetBy:n), b = hex.index(a,offsetBy:2)
      return UInt8(hex[a..<b],radix:16)!
    }
    ledger.testSigningKey(Data(bytes))
    try ledger.testEpoch(ids.s("ledger"))
    attachment = try ledger.testAttachment(ids.s("root"))
  }
  func rpc(_ method: String, _ args: Row, native: Bool = false) throws -> Row {
    let r = try autoreleasepool { try ledger.call(method,args,attachment:attachment,native:native) }
    if dropReply { dropReply = false; lostReplies += 1 } else { deliveredReplies += 1 }
    return r
  }
  func status() throws -> Row { try rpc("status",["protocol":2]) }
  func issue(_ lane: String, native: Bool = false, nonce: String? = nil) throws -> Row {
    let s = try status(), snapshot = try ledger.testState()
    let producer = native ? "nativeDispatcher" : "dartRoot"
    let issuer = snapshot.row("request_ticket")!.row(attachment.id+":"+producer)!.row(lane)!
    if nonce == nil, issuer.s("state") == "unassigned", let existing = issuer.row("ticket") { return try ccCopy(existing) }
    let ordinal = issuer.n("ordinal")+1
    return try rpc("issueIntentTicket",["protocol":2,"ledgerEpoch":s.s("ledgerEpoch"),"processEpoch":s.s("processEpoch"),"rootId":attachment.id,"producer":producer,"producerCapability":attachment.capability(producer),"intentOrdinal":ordinal,"intentNonce":nonce ?? ccUUID(),"consumerOwner":ids.s("consumer"),"lane":lane],native:native).row("ticket")!
  }
  func stage(_ method: String, _ payload: Row, native: Bool = false) throws -> Row {
    let lane = (CampaignControlV2Codec.schema["x-businessMethods"] as! [String:[String:Any]])[method]!["lane"] as! String
    let ticket = try issue(lane,native:native)
    let seq = try status().row("lanes")!.row(lane)!.n("nextSeq")
    return try rpc("stageRequest",["ticket":ticket,"expectedNext":seq,"command":Row(dictionary:["businessMethod":method,"payload":payload])],native:native).row("handle")!
  }
  func executeAndAck(_ h: Row, native: Bool = false) throws -> Row {
    let r = try rpc("executeRequest",["handle":h],native:native)
    _ = try rpc("consumeRequest",["handle":h,"consumption":"metadata_registered"],native:native)
    _ = try rpc("ackRequest",["handle":h],native:native)
    return r.row("reply")!.row("result")!
  }
  func command(_ m: String, _ p: Row, native: Bool = false) throws -> Row {
    try executeAndAck(stage(m,p,native:native),native:native)
  }
  func seed(_ args: Row) throws -> Row {
    let state = try ledger.testState(), control = state.row("control")!
    control["ledgerEpoch"] = ids.s("ledger"); control["health"] = "Ready"; control["boundDbUuid"] = ids.s("db")
    control["schemaVersion"] = args.n("schemaVersion")
    try ledger.testSeed(state)
    if args.b("activeDriverOwnedByOtherRoot") {
      let other = V2OwnedClient(ledger:ledger,attachment:try ledger.attach(),db:ids.s("db"))
      let reserved = try other.command("enterOrCoalesceDriver",["dbUuid":ids.s("db")])
      _ = try other.command("enterUnit",["handle":reserved.s("handle")]); busyOwner = other
    }
    if args.n("rootCount") == 10000 { try seedCapacity() }
    // The default seed issues both real native tickets, not arbitrary fixture
    // capability insertion. These reproduce the common wire assets exactly.
    if args.n("schemaVersion") == 2 && args.n("rootCount") != 10000 {
      for lane in ["work","settle"] { _ = try issue(lane,nonce:ids.s("nonce")) }
    }
    return try projection([:])
  }
  func owner() -> V2OwnedClient { V2OwnedClient(ledger:ledger,attachment:attachment,db:ids.s("db"),consumer:ids.s("consumer")) }
  func projection(_ reply: Row) throws -> Row {
    let state = try ledger.testState(), c = state.row("control")!, output = try ccCopy(reply)
    if let business = reply.row("reply")?.row("result") { for k in business.allKeys { output[k] = business[k] } }
    output["schemaVersion"] = c.n("schemaVersion")
    for (key,table) in [("receiptCount","request_receipt"),("headCount","request_head"),("participantCount","participant"),("permitCount","permit"),("barrierCount","barrier"),("rootCount","request_root"),("producerRowCount","request_ticket"),("evaluationEventCount","evaluation_event")] {
      output[key] = state.row(table)?.count ?? 0
    }
    for lane in ["work","settle"] {
      if let cursor = state.row("request_lane")?.row(attachment.id+":"+lane) {
        let n = cursor.n("acceptedThrough")
        output["acceptedThrough."+lane] = n; output["nextSeq."+lane] = n == Int64.max ? NSNull() : NSNumber(value:n+1)
      }
    }
    if let producer = state.row("request_ticket")?.row(attachment.id+":dartRoot")?.row("work") { output["producerIntentOrdinal"] = producer.n("ordinal") }
    output["assignedSeq"] = reply.row("handle")?["seq"] ?? NSNull()
    output["capacityWait"] = ledger.testCapacityWait()
    output["droppedReplyCount"] = lostReplies
    return output
  }
  func action(_ name: String, _ args: Row) throws -> Row {
    let before = try ledger.testState()
    func allocations(_ state: Row) -> Int { ["participant","permit","barrier"].reduce(0) { $0 + (state.row($1)?.count ?? 0) } }
    let response: Row
    do {
      switch name {
      case "seed": return try seed(args)
      case "inspect": response = [:]
      case "inspect_legacy_migration": response = try v2CheckLegacyMigration(ledger,root)
      case "verified_shared_bootstrap_and_write":
        let source = owner(), sql = try V2FixtureSQL(path:root.appendingPathComponent("verified-write.sqlite").path)
        var verified = 0
        try source.bootstrap { _ = try sql.rowCount(); verified += 1 }
        try source.cycle(sql); let commits = sql.commits; try sql.close()
        response = ["bootstrapVerifiedCount":verified,"actualSqlCommits":commits]
      case "reject_removed_ios_entry_before_store_open": response = try v2RemovedEntryPolicy(root.appendingPathComponent("must-remain-unused"))
      case "reject_boolean_completion_payload":
        do { _ = try attachment.session.finish(["protocol":2,"resourcesEnded":true]); throw NSError(domain:"boolean proof accepted",code:1) }
        catch CampaignFailure.lifecycle("Invalid") { response = ["error":"Invalid"] }
      case "attempt_cross_session_finish":
        let p = try v2CompletionArgs(ledger,attachment); p["sessionId"] = ccUUID()
        do { _ = try attachment.session.finish(p); throw NSError(domain:"foreign session accepted",code:1) }
        catch CampaignFailure.lifecycle("CompletionMismatch") { response = ["error":"CompletionMismatch"] }
      case "attempt_finish_with_live_native_resources":
        let source = owner()
        _ = try source.command("enterOrCoalesceDriver",["dbUuid":ids.s("db")])
        let p = try v2CompletionArgs(ledger,attachment)
        do { _ = try attachment.session.finish(p); throw NSError(domain:"live root collected",code:1) }
        catch CampaignFailure.lifecycle("CompletionPending") { response = ["error":"CompletionPending"] }
      case "fill_reserved_receipt":
        capacityWork = try stage("enterOrCoalesceDriver",["dbUuid":ids.s("db")]); response = try rpc("executeRequest",["handle":capacityWork!])
      case "attach_root": _ = try ledger.attach(); throw NSError(domain:"full roots admitted",code:1)
      case "settle_existing_root":
        _ = try rpc("ackRequest",["handle":capacitySettle!])
        try capacitySql!.commitWrite()
        capacitySettle = try stage("actualTxnEnd",["permitId":capacityPermit])
        let r = try rpc("executeRequest",["handle":capacitySettle!]).row("reply")!.row("result")!
        response = ["actualClosed":r.s("code") == "Closed"]
      case "ack_gc":
        for h in [capacityWork!,capacitySettle!] {
          _ = try rpc("consumeRequest",["handle":h,"consumption":"cleanup_confirmed"])
          _ = try rpc("ackRequest",["handle":h])
        }
        let source = owner()
        _ = try source.command("end",["handle":capacityChild])
        let newChild = try source.command("reserveUnit",["dbUuid":ids.s("db"),"parentHandle":capacityDriver,"unit":"U-M2","covered":true])
        try capacitySql!.close()
        response = ["existingRootAdmissionRecovered":newChild.s("code") == "Reserved"]
      case "rpc":
        let r = args.row("rpc")!; response = try rpc(r.s("method"),r.row("args")!)
      case "drop_next_reply": dropReply = true; response = [:]
      case "inject_rollback": ledger.rollbackBeforeReceipt = true; response = [:]
      case "inject_ambiguous_commit": ledger.faultAfterDurableCommit = true; response = [:]
      case "stage_with_delta":
        let wire = try ccCopy(Row(dictionary:(vectors["wireExamples"] as! [[String:Any]])[0])); let a = try ccCopy(wire.row("args")!)
        a["expectedNext"] = a.n("expectedNext")+args.n("seqDelta"); response = try rpc("stageRequest",a)
      case "stage_with_other_nonce":
        let t = try issue("work",native:true)
        response = try rpc("stageRequest",["ticket":t,"expectedNext":Int64(1),"command":Row(dictionary:["businessMethod":"enterOrCoalesceDriver","payload":Row(dictionary:["dbUuid":ids.s("db")])])],native:true)
      case "legacy_rpc": response = try rpc("beginBootstrap",args)
      case "native_complete_coalesced_request": response = try command("enterOrCoalesceDriver",["dbUuid":ids.s("db")],native:true)
      case "cross_lane_consume":
        let wire = try ccCopy(Row(dictionary:(vectors["wireExamples"] as! [[String:Any]])[1])); let h = try ccCopy(wire.row("args")!.row("handle")!)
        h["lane"] = args.s("targetLane"); response = try rpc("consumeRequest",["handle":h,"consumption":"observed"])
      case "gc": response = [:] // ACK already collected terminal history in the real transaction.
      case "barrier_A_bootstrap_enter_observe_end_ack": response = try v2BarrierARunStep1(args,stash:&barrierAWorlds)
      case "barrier_A_drain_last_native_pending_and_finish": response = try v2BarrierARunStep2(barrierAWorlds)
      case "barrier_A_new_scope_try_all_normal_admissions": response = try v2BarrierARunStep3(barrierAWorlds)
      case "barrier_B_A_acquire_expire_B_acquire_ack": response = try v2BarrierBRunStep1(args)
      case "barrier_B_wrong_binding_release": response = try v2BarrierBRunStep2(args)
      case "barrier_B_original_release_before_ack": response = try v2BarrierBRunStep3()
      case "barrier_B_original_consume_ack_and_B_release": response = try v2BarrierBRunStep4()
      case "barrier_C_stop_then_original_mismatch": response = try v2BarrierCRunStep1(args)
      case "barrier_C_finish_real_permits_release_B_try_new_work": response = try v2BarrierCRunStep2()
      case "barrier_observation_same_uuid": response = try v2BarrierSameUuidStep(args)
      case "barrier_observation_after_legitimate_db_exchange": response = try v2BarrierOldExchangeStep()
      case "barrier_observation_ended_and_missing_handle": response = try v2BarrierEndedMissingStep()
      case "barrier_hold_open_permits_or_native_effect": response = try v2BarrierHoldStep1(args)
      case "barrier_close_actual_permits_effect_and_recheck": response = try v2BarrierHoldStep2()
      case "barrier_public_owner_name_spoof": response = try v2BarrierSpoofStep(args)
      case "barrier_load_legacy_origin_absent_under_live_owner": response = try v2BarrierLegacyStep()
      case "barrier_release_original_ordinary_and_unknown": response = try v2BarrierReleaseOrdinaryUnknownStep()
      case "native_hold_related_accepted_control_effect": response = try v2BarrierAffectedHoldRelated()
      case "native_status_name_does_not_prove_readonly": response = try v2BarrierAffectedNoNameExclusion(args)
      case "native_hold_unrelated_readonly_reply_after_related_end": response = try v2BarrierAffectedUnrelatedHold()
      case "native_verify_production_callback_and_test_facade_separation": response = try v2BarrierAffectedFacadeCheck()
      case "barrier_start_actual_process_A_unconfirmed_owners": response = try v2Barrier38Step1(root:root,args:args)
      case "barrier_second_OS_process_tries_owner_while_A_alive": response = try v2Barrier38Step2(root:root)
      case "barrier_engine_detach_ttl_worker_success_in_live_A": response = try v2Barrier38Step3()
      case "barrier_exit_A_start_actual_process_B_recover": response = try v2Barrier38Step4()
      case "corrupt_control_with_independent_authority_variants": response = try v2CorruptStep1(root:root,args:args)
      case "corrupt_retry_in_live_process_then_actual_reboot": response = try v2CorruptStep2(root:root)
      case "corrupt_inject_actual_durable_faults": response = try v2FaultStep1(root:root,args:args)
      case "corrupt_restart_after_each_fault_verify_preserved_family": response = try v2FaultStep2(root:root)
      case "ios_recovery_deferred_surface_and_personal_paths": response = try v2RecoveryDeferredSurface(args)
      default: throw NSError(domain:"Unimplemented native golden action: "+name,code:1)
      }
    } catch let e as CampaignFailure {
      response = ccErrorEnvelope(e); response["error"] = response.s("code")
    }
    let output = try projection(response)
    output["rootGcCount"] = (before.row("request_root")?.count ?? 0)-(try ledger.testState().row("request_root")?.count ?? 0)
    output["newAllocationCount"] = max(0,allocations(try ledger.testState())-allocations(before))
    last = output
    return output
  }
}

final class V2ProcessDriver: ControlV2GoldenDriver {
  let repo: URL
  let evidence: URL
  var folder: URL!
  var process: Process!
  var input: FileHandle!
  var output: FileHandle!
  init(repo: URL, evidence: URL) { self.repo = repo; self.evidence = evidence }
  func start() throws {
    process = Process(); process.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
    process.arguments = ["--backend",repo.path,folder.path]
    let i = Pipe(), o = Pipe(); process.standardInput = i; process.standardOutput = o
    process.standardError = FileHandle.standardError
    try process.run(); input = i.fileHandleForWriting; output = o.fileHandleForReading
  }
  func stop() {
    if let input = input { try? input.close() }
    if let process = process { process.waitUntilExit() }
    process = nil; input = nil; output = nil
  }
  deinit { stop() }
  func reset(_ seed: [String:Any]) throws {
    stop(); folder = evidence.appendingPathComponent("native-"+ccUUID(),isDirectory:true)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    try start(); _ = try act("seed",seed)
  }
  func act(_ action: String, _ args: [String:Any]) throws -> [String:Any] {
    if action == "open_old_full_control_db_after_real_process_gone" {
      stop()
      let seeder = Process(); seeder.executableURL = URL(fileURLWithPath:CommandLine.arguments[0]); seeder.arguments = ["--legacy-seed",folder.path]
      try seeder.run(); seeder.waitUntilExit()
      guard seeder.terminationStatus == 0 else { throw NSError(domain:"legacy seeder failed",code:1) }
      try start(); return try act("inspect_legacy_migration",[:])
    }
    if ["process_restart_migrate","crash_before_kick"].contains(action) {
      if action == "crash_before_kick" { process.terminate(); process.waitUntilExit(); input = nil; output = nil; process = nil }
      else { stop() }
      try start(); return try act("inspect",[:])
    }
    let data = try JSONSerialization.data(withJSONObject:["action":action,"args":args]) + Data([10])
    try input.write(contentsOf:data)
    var result = Data()
    while true {
      let byte = try output.read(upToCount:1) ?? Data()
      guard !byte.isEmpty else { throw NSError(domain:"native backend exited",code:1) }
      if byte[0] == 10 { break }; result.append(byte)
    }
    let reply = try JSONSerialization.jsonObject(with:result) as! [String:Any]
    if let failure = reply["harnessFailure"] { throw NSError(domain:String(describing:failure),code:1) }
    return reply
  }
}

@main struct V2RuntimeMain {
  static func main() {
    do { try run() } catch { fputs("FAIL \(error)\n",stderr); exit(1) }
  }
  static func run() throws {
    if CommandLine.arguments[1] == "--wire-host" { try v2WireHost(URL(fileURLWithPath:CommandLine.arguments[2])); return }
    if CommandLine.arguments[1] == "--resources" { try v2ResourceChecks(); return }
    if CommandLine.arguments[1] == "--legacy-seed" { try v2LegacySeed(URL(fileURLWithPath:CommandLine.arguments[2])); return }
    if CommandLine.arguments[1] == "--lifecycle" { try v2LifecycleSupplemental(); return }
    if CommandLine.arguments[1] == "--p2-1-probe" { try v2DbResetBarrierOrphanProbe(); return }
    if CommandLine.arguments[1] == "--p2-1-b" { try v2BarrierCaseBLateRelease(); return }
    if CommandLine.arguments[1] == "--p2-1-c" { try v2BarrierCaseCFencedObserved(); return }
    if CommandLine.arguments[1] == "--barrier-x7" {
      let r = try v2BarrierUncoveredHold()
      guard (r["uncoveredBlocked"] as? Bool ?? false) && (r["uncoveredReleasedAfterEnd"] as? Bool ?? false) else { throw NSError(domain:"x7 probe failed",code:1) }
      print("PASS X7 uncovered Running blocks release, end releases"); return
    }
    if CommandLine.arguments[1] == "--barrier-xroot" {
      let r = try v2BarrierCrossRootEffects()
      guard (r["crossRootBlocked"] as? Bool ?? false) && (r["crossRootReleasedAfterDrain"] as? Bool ?? false) else { throw NSError(domain:"xroot probe failed",code:1) }
      print("PASS cross-root effect blocks internal release, drain releases"); return
    }
    if CommandLine.arguments[1] == "--barrier38" { try v2Barrier38Child(URL(fileURLWithPath:CommandLine.arguments[2]),Array(CommandLine.arguments.dropFirst(3))); return }
    if CommandLine.arguments[1] == "--corrupt-child" { try v2CorruptChild(URL(fileURLWithPath:CommandLine.arguments[2]),Array(CommandLine.arguments.dropFirst(3))); return }
    if CommandLine.arguments[1] == "--auth-soak" {
      let result = try v2RunAuthWriteCycles(Int(CommandLine.arguments[2])!)
      print(try ccCanonical(result)); return
    }
    if CommandLine.arguments[1] == "--short-roots" {
      print(try ccCanonical(v2RunShortRoots(Int(CommandLine.arguments[2])!))); return
    }
    if CommandLine.arguments[1] == "--backend" {
      let backend = try V2NativeBackend(root:URL(fileURLWithPath:CommandLine.arguments[3]),repo:URL(fileURLWithPath:CommandLine.arguments[2]))
      while let line = readLine() {
        try autoreleasepool {
          do {
            let data = try JSONSerialization.jsonObject(with:Data(line.utf8),options:.mutableContainers) as! Row
            let reply = try backend.action(data.s("action"),data.row("args")!)
            print(try ccCanonical(reply)); fflush(stdout)
          } catch { print(try ccCanonical(["harnessFailure":String(describing:error)])); fflush(stdout) }
        }
      }
      return
    }
    let repo = URL(fileURLWithPath:CommandLine.arguments[1]), evidence = URL(fileURLWithPath:CommandLine.arguments[2])
    let v = try controlV2Assets(repo,"golden-transitions.json")
    let driver = V2ProcessDriver(repo:repo,evidence:evidence)
    let selected = CommandLine.arguments.count > 4 && CommandLine.arguments[3] == "--scenario" ? CommandLine.arguments[4] : nil
    var passed = 0, deferred = 0, unavailable: [String] = []
    for scenario in v["scenarios"] as! [[String:Any]] {
      let name = scenario["name"] as! String
      if let selected = selected, name != selected { continue }
      let ios = (scenario["platforms"] as! [String:[String:Any]])["ios"]!
      if (ios["executor"] ?? scenario["executor"]) as? String != "native_only" { print("DELEGATED \(scenario["caseId"]!) \(name)"); continue }
      if (ios["mode"] as? String) == "DEFERRED_IOS" { deferred += 1; print("DEFERRED_IOS \(scenario["caseId"]!) \(name)"); continue }
      var seed = v["defaultSeed"] as! [String:Any]
      for source in [scenario["seed"],ios["seed"]] { for (key,value) in source as? [String:Any] ?? [:] { seed[key] = value } }
      try driver.reset(seed)
      let steps = ios["steps"] as? [[String:Any]] ?? scenario["steps"] as! [[String:Any]]
      do {
        for step in steps {
          let action = step["action"] as! String, args = step["args"] as! [String:Any]
          let actual: [String:Any]
          actual = try driver.act(action,args)
          for (key,expected) in step["expect"] as! [String:Any] {
            guard CampaignControlV2Codec.equal(actual[key] ?? NSNull(),expected) else {
              throw NSError(domain:"\(name)/\(action)/\(key): actual=\(actual[key] ?? NSNull()) expected=\(expected)",code:1)
            }
          }
        }
        passed += 1; print("PASS \(name)"); fflush(stdout)
      } catch {
        if String(describing:error).contains("Unimplemented native golden action") {
          unavailable.append(name); print("NOT_IMPLEMENTED \(name): \(error)"); fflush(stdout)
        } else { throw error }
      }
    }
    driver.stop(); if !unavailable.isEmpty { throw NSError(domain:"assigned native adapters missing",code:1) }
    print("Native runtime scenarios passed=\(passed); DEFERRED_IOS=\(deferred); NOT_IMPLEMENTED=\(unavailable.count); total=\(passed+unavailable.count+deferred)")
  }
}
#endif
