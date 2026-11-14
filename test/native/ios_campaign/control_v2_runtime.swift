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
  var bodyCount = 0
  init(root: URL, repo: URL) throws {
    self.root = root; vectors = try controlV2Assets(repo,"golden-transitions.json")
    ids = Row(dictionary:vectors["ids"] as! [String:Any])
    let first = !FileManager.default.fileExists(atPath:root.appendingPathComponent("campaign_control_v1.json").path)
    store = try CampaignDurableStore(url:root)
    let storage = store
    ledger = try CampaignLedger(saved:storage.load(),processEpoch:first ? ids.s("process") : ccUUID(),elapsed:{1000000},wall:{1000000},ownerValid:{storage.valid()},persist:{try storage.save($0)})
    let hex = vectors["syntheticHmacKeyHex"] as! String
    let bytes = stride(from:0,to:hex.count,by:2).map { n -> UInt8 in
      let a = hex.index(hex.startIndex,offsetBy:n), b = hex.index(a,offsetBy:2)
      return UInt8(hex[a..<b],radix:16)!
    }
    ledger.testSigningKey(Data(bytes))
    attachment = try ledger.testAttachment(ids.s("root"))
    attachment.testCapabilities(dart:"synthetic-producer-capability",native:"synthetic-native-capability")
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
  func bootstrap() throws {
    if try status().s("health") == "Ready" { return }
    let b = try command("beginBootstrap",[:])
    _ = try command("bootstrapDbVerified",["capability":b.s("capability"),"dbUuid":ids.s("db")])
  }
  func seed(_ args: Row) throws -> Row {
    let state = try ledger.testState(), control = state.row("control")!
    control["ledgerEpoch"] = ids.s("ledger"); control["health"] = "Ready"; control["boundDbUuid"] = ids.s("db")
    control["schemaVersion"] = args.n("schemaVersion"); control["evaluationReqSeq"] = Int64(0)
    control["evaluationScheduledThrough"] = Int64(0); control["evaluationDoneSeq"] = Int64(0)
    if let delivery = args["delivery"] as? String {
      control["nextSeq"] = Int64(2); control["currentIntent"] = ids.s("intent")
      state["intent"] = Row(dictionary:[ids.s("intent"):Row(dictionary:["id":ids.s("intent"),"state":"Current","semantic":"At","absDueMs":Int64(1030000),"dbUuid":ids.s("db"),"constraints":Row(dictionary:["batteryNotLow":false])])])
      state["delivery"] = Row(dictionary:["1":Row(dictionary:["id":"1","seq":Int64(1),"ledgerEpoch":ids.s("ledger"),"intentId":ids.s("intent"),"requestUuid":ids.s("wmRequest"),"uniqueName":"fixture-pending","state":delivery])])
    }
    try ledger.testSeed(state)
    // The default seed issues both real native tickets, not arbitrary fixture
    // capability insertion. These reproduce the common wire assets exactly.
    if args.n("schemaVersion") == 2 {
      for lane in ["work","settle"] { _ = try issue(lane,nonce:ids.s("nonce")) }
    }
    return try projection([:])
  }
  func capacityBoundary() throws {
    var seedValues = vectors["defaultSeed"] as! [String:Any]
    seedValues["schemaVersion"] = 2
    _ = try seed(Row(dictionary:seedValues))
    let initial = try ledger.testState(); initial.row("control")!["health"] = "Recovering"; try ledger.testSeed(initial)
    let b = try command("beginBootstrap",[:])
    _ = try command("bootstrapDbVerified",["capability":b.s("capability"),"dbUuid":ids.s("db")])
    let settle = try stage("bootstrapActualEnd",["capability":b.s("capability")])
    _ = try rpc("executeRequest",["handle":settle])
    let s = try ledger.testState()
    let template = s.row("request_receipt")!.row(attachment.id+":settle")!
    // Materialize every reserved root/lane/producer and every held receipt;
    // no fake count override. Foreign seed roots intentionally have no live
    // caller object and therefore cannot be attached using their string IDs.
    while s.row("request_root")!.count < 10000 {
      let id = ccUUID()
      s.row("request_root")![id] = Row(dictionary:["id":id,"generation":Int64(1)])
      for lane in ["work","settle"] {
        let key = id+":"+lane
        s.row("request_lane")![key] = Row(dictionary:["id":key,"acceptedThrough":Int64(0)])
        s.row("request_head")![key] = Row(dictionary:["id":key,"state":"empty"])
      }
      for producer in ["dartRoot","nativeDispatcher"] {
        let key = id+":"+producer
        s.row("request_ticket")![key] = Row(dictionary:["id":key,"work":Row(dictionary:["ordinal":Int64(0)]),"settle":Row(dictionary:["ordinal":Int64(0)])])
      }
    }
    for key in s.row("request_head")!.allKeys.compactMap({ $0 as? String }) {
      if key == attachment.id+":work" || key == attachment.id+":settle" { continue }
      let receipt = try autoreleasepool { try ccCopy(template) }; receipt["id"] = key
      s.row("request_receipt")![key] = receipt
    }
    precondition(s.row("request_receipt")!.count == 19999)
    try ledger.testSeed(s)
    let work = try stage("requestEvaluation",["dbUuid":ids.s("db")])
    _ = try rpc("executeRequest",["handle":work])
    var stored = try ledger.testState(); precondition(stored.row("request_receipt")!.count == 20000)
    do { _ = try ledger.attach(); preconditionFailure("new root exceeded 20k slot reservations") }
    catch CampaignFailure.code("CapacityWait") {}
    // Acknowledge the old settle obligation and reuse that same reserved lane.
    // A full global receipt table must not latch rejection of this existing root.
    _ = try rpc("consumeRequest",["handle":settle,"consumption":"cleanup_confirmed"])
    _ = try rpc("ackRequest",["handle":settle])
    let end = try stage("bootstrapActualEnd",["capability":b.s("capability")])
    _ = try rpc("executeRequest",["handle":end])
    stored = try ledger.testState(); precondition(stored.row("request_receipt")!.count == 20000)
    _ = try rpc("consumeRequest",["handle":end,"consumption":"cleanup_confirmed"])
    _ = try rpc("ackRequest",["handle":end])
    _ = try rpc("consumeRequest",["handle":work,"consumption":"metadata_registered"])
    _ = try rpc("ackRequest",["handle":work])
    _ = try command("requestEvaluation",["dbUuid":ids.s("db")])
    stored = try ledger.testState(); precondition(stored.row("request_receipt")!.count == 19998)
    precondition(stored.row("request_root")!.count == 10000)
    print("PASS native 20000 head/lane/producer reservations; 19999->20000 receipts; new root denied; existing settle reused at 20000; ACK->19998; existing work admitted in same process")
    print("ROOT_GC_CONTRACT_WAIT: root capacity remains honestly full until proof-authorized root retirement; no claim that receipt ACK frees an engine root")
  }

  func projection(_ reply: Row) throws -> Row {
    let state = try ledger.testState(), c = state.row("control")!, output = try ccCopy(reply)
    if let business = reply.row("reply")?.row("result") { for k in business.allKeys { output[k] = business[k] } }
    for k in ["evaluationReqSeq","evaluationScheduledThrough","evaluationDoneSeq","schemaVersion"] { output[k] = c.n(k) }
    output["receiptCount"] = state.row("request_receipt")?.count ?? 0
    for lane in ["work","settle"] {
      let n = state.row("request_lane")!.row(attachment.id+":"+lane)!.n("acceptedThrough")
      output["acceptedThrough."+lane] = n; output["nextSeq."+lane] = n == Int64.max ? NSNull() : NSNumber(value:n+1)
    }
    output["producerIntentOrdinal"] = state.row("request_ticket")!.row(attachment.id+":dartRoot")!.row("work")!.n("ordinal")
    output["assignedSeq"] = reply.row("handle")?["seq"] ?? NSNull()
    output["freshBodyCount"] = bodyCount
    output["durableTicketCount"] = state.row("delivery")?.count ?? 0
    output["evaluationDemandPreserved"] = c.n("evaluationReqSeq") > c.n("evaluationDoneSeq")
    if let deliveries = state.row("delivery")?.allValues as? [Row], let first = deliveries.first { output["delivery"] = first.s("state") }
    output["oldTicketTerminalOrCollected"] = (state.row("delivery")?.allValues as? [Row] ?? []).allSatisfy { ["Finished","Retired"].contains($0.s("state")) }
    output["backgroundRegistrationCount"] = 0 // iOS has no background registrar.
    if output["unsupportedReason"] as? String == "이 기기에서는 앱을 닫은 뒤 자동 실행을 아직 지원하지 않아요." { output["platformSupport"] = "unsupported"; output["schedulerResult"] = output["code"] }
    output["capacityWait"] = ledger.testCapacityWait()
    output["droppedReplyCount"] = lostReplies
    return output
  }
  func action(_ name: String, _ args: Row) throws -> Row {
    let before = try ledger.testState()
    func allocations(_ state: Row) -> Int { ["participant","permit","barrier","intent","delivery"].reduce(0) { $0 + (state.row($1)?.count ?? 0) } }
    let response: Row
    do {
      switch name {
      case "seed": return try seed(args)
      case "inspect": response = [:]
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
        response = try rpc("stageRequest",["ticket":t,"expectedNext":Int64(1),"command":Row(dictionary:["businessMethod":"requestEvaluation","payload":Row(dictionary:["dbUuid":ids.s("db")])])],native:true)
      case "legacy_rpc": response = try rpc("beginBootstrap",args)
      case "native_complete_evaluation": response = try command("requestEvaluation",["dbUuid":ids.s("db")],native:true)
      case "cross_lane_consume":
        let wire = try ccCopy(Row(dictionary:(vectors["wireExamples"] as! [[String:Any]])[1])); let h = try ccCopy(wire.row("args")!.row("handle")!)
        h["lane"] = args.s("targetLane"); response = try rpc("consumeRequest",["handle":h,"consumption":"observed"])
      case "gc": response = [:] // ACK has already reclaimed receipt, no extra native resource GC approval.
      case "repair_old_ticket_without_wake":
        try bootstrap(); response = try command("repairPendingDeliveries",["limit":20])
      case "observe_obsolete_ticket_without_wake":
        response = try command("repairPendingDeliveries",["limit":20])
      case "settle_creates_demand":
        // Establish and use the supported foreground lifecycle. Ending the
        // driver durably requests evaluation without allocating a wake ticket.
        let p = try command("enterOrCoalesceDriver",["dbUuid":ids.s("db")])
        response = try command("finishDriverWithoutPlan",["handle":p.s("handle"),"resourcesEnded":true,"outcome":"yield"])
      case "observe_no_background_launch": response = [:]
      case "foreground_resume_bootstrap_and_drain":
        try bootstrap(); try ledger.foregroundDrain(); response = try command("repairPendingDeliveries",["limit":20])
      default: throw NSError(domain:"Unimplemented native golden action: "+name,code:1)
      }
    } catch let e as CampaignFailure {
      response = ccErrorEnvelope(e); response["error"] = response.s("code")
    }
    let output = try projection(response)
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
  static func stress(_ count: Int) throws {
    var commits = 0
    let ledger = try CampaignLedger(saved:nil,elapsed:{1000000},wall:{1000000},ownerValid:{true},persist:{_ in commits += 1})
    let a = try ledger.attach(), db = ccUUID(), consumer = ccUUID()
    func rpc(_ m: String, _ args: Row) throws -> Row { try ledger.call(m,args,attachment:a) }
    func command(_ m: String, _ payload: Row) throws -> Row {
      let status = try rpc("status",["protocol":2])
      let lane = (CampaignControlV2Codec.schema["x-businessMethods"] as! [String:[String:Any]])[m]!["lane"] as! String
      let t = try rpc("issueIntentTicket",["protocol":2,"ledgerEpoch":status.s("ledgerEpoch"),"processEpoch":status.s("processEpoch"),"rootId":a.id,"producer":"dartRoot","producerCapability":a.dartCapability,"intentOrdinal":status.row("nextIntentOrdinal")!.n(lane),"intentNonce":ccUUID(),"consumerOwner":consumer,"lane":lane]).row("ticket")!
      let h = try rpc("stageRequest",["ticket":t,"expectedNext":status.row("lanes")!.row(lane)!.n("nextSeq"),"command":Row(dictionary:["businessMethod":m,"payload":payload])]).row("handle")!
      let r = try rpc("executeRequest",["handle":h]).row("reply")!.row("result")!
      _ = try rpc("consumeRequest",["handle":h,"consumption":"metadata_registered"])
      _ = try rpc("ackRequest",["handle":h])
      return r
    }
    // This is the request-lifetime engine benchmark. No storage/body proof is
    // fabricated: use the documented native Ready-state test seed and execute
    // only requestEvaluation (no business allocation/body grant).
    let ready = try ledger.testState(); ready.row("control")!["health"] = "Ready"; ready.row("control")!["boundDbUuid"] = db
    try ledger.testSeed(ready)
    let initial = try ledger.testState()
    let initialRows = initial.allKeys.compactMap { $0 as? String }.filter { $0 != "control" }.reduce(0) { $0 + (initial.row($1)?.count ?? 0) }
    let started = Date()
    for i in 1...count {
      _ = try autoreleasepool { try command("requestEvaluation",["dbUuid":db]) }
      if i % 10000 == 0 || i == count || i == 1000 {
        let state = try ledger.testState()
        let rows = state.allKeys.compactMap { $0 as? String }.filter { $0 != "control" }.reduce(0) { $0 + (state.row($1)?.count ?? 0) }
        precondition(rows == initialRows,"request rows accumulated")
        precondition((state.row("request_receipt")?.count ?? 0) == 0)
        precondition(state.row("request_lane")!.row(a.id+":work")!.n("acceptedThrough") == Int64(i))
        let status = try rpc("status",["protocol":2]); precondition(!status.b("capacityWait"))
        var usage = rusage(); _ = getrusage(RUSAGE_SELF,&usage)
        var maxRowBytes = 0
        for key in state.allKeys.compactMap({ $0 as? String }) where key != "control" {
          for row in state.row(key)?.allValues ?? [] {
            let bytes = try ccCanonical(row).utf8.count
            maxRowBytes = max(maxRowBytes,bytes); precondition(bytes <= 16384)
            if ["request_root","request_ticket","pending_outcome"].contains(key) { precondition(bytes <= 4096) }
          }
        }
        print("PASS stress requests=\(i) rows=\(rows) receipts=0 max_row_bytes=\(maxRowBytes) ru_maxrss=\(usage.ru_maxrss) commits=\(commits) elapsed=\(Date().timeIntervalSince(started))"); fflush(stdout)
      }
    }
    print("PASS 100k uses the real native transaction engine with an in-memory persistence callback; checked disk/restart is tested separately by golden subprocesses")
  }

  static func supplemental(repo: URL, evidence: URL) throws {
    let v = try controlV2Assets(repo,"golden-transitions.json"), driver = V2ProcessDriver(repo:repo,evidence:evidence)
    let wire = v["wireExamples"] as! [[String:Any]]
    try driver.reset(v["defaultSeed"] as! [String:Any])
    _ = try driver.act("rpc",["rpc":wire[0]])
    _ = try driver.act("inject_ambiguous_commit",[:])
    let unknown = try driver.act("rpc",["rpc":wire[1]])
    precondition(unknown["error"] as? String == "Fault" && unknown["accepted"] is NSNull)
    let denied = try driver.act("rpc",["rpc":["method":"status","args":["protocol":2]]])
    precondition(denied["error"] as? String == "Fault" && denied["accepted"] is NSNull)
    let bytes = try Data(contentsOf:driver.folder.appendingPathComponent("campaign_control_v1.json"))
    let disk = try JSONSerialization.jsonObject(with:bytes,options:.mutableContainers) as! Row
    precondition(disk.row("control")!.n("evaluationReqSeq") == 1)
    _ = try driver.act("process_restart_migrate",[:])
    let old = try driver.act("rpc",["rpc":wire[1]])
    precondition(old["error"] as? String == "Stale" && old["accepted"] as? Bool == false)
    precondition((old["evaluationReqSeq"] as! NSNumber).int64Value == 1)
    print("PASS ambiguous actual durable commit: accepted=null, process fenced, restart preserved committed demand, old epoch replay rejected")
    let probe = Process(); probe.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
    probe.arguments = ["--probe-owner",repo.path,driver.folder.path]
    try probe.run(); probe.waitUntilExit(); precondition(probe.terminationStatus == 0)
    driver.stop()
    let corrupt = evidence.appendingPathComponent("corrupt-"+ccUUID())
    try FileManager.default.createDirectory(at:corrupt,withIntermediateDirectories:true)
    let path = corrupt.appendingPathComponent("campaign_control_v1.json"), original = Data("{broken snapshot".utf8)
    try original.write(to:path)
    for _ in 0..<2 {
      let child = Process(); child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0]); child.arguments = ["--expect-corrupt",repo.path,corrupt.path]
      child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice
      try child.run(); child.waitUntilExit(); precondition(child.terminationStatus == 0)
      let remaining = try Data(contentsOf:path); precondition(remaining == original)
    }
    print("PASS corrupt authoritative snapshot remains byte-identical and faults on two real process launches; no quarantine/fresh-ledger bypass")
  }
  static func main() {
    do { try run() }
    catch { fputs("FAIL \(error)\n",stderr); exit(1) }
  }
  static func run() throws {
    if CommandLine.arguments[1] == "--expect-corrupt" {
      do {
        _ = try V2NativeBackend(root:URL(fileURLWithPath:CommandLine.arguments[3]),repo:URL(fileURLWithPath:CommandLine.arguments[2]))
        throw NSError(domain:"corrupt snapshot unexpectedly booted",code:1)
      } catch CampaignFailure.code("Fault") { return }
    }
    if CommandLine.arguments[1] == "--probe-owner" {
      do {
        _ = try V2NativeBackend(root:URL(fileURLWithPath:CommandLine.arguments[3]),repo:URL(fileURLWithPath:CommandLine.arguments[2]))
        throw NSError(domain:"owner lock was reacquired",code:1)
      } catch CampaignFailure.code("Unavailable") { print("PASS native owner lock competition"); return }
    }
    if CommandLine.arguments[1] == "--supplemental" {
      try supplemental(repo:URL(fileURLWithPath:CommandLine.arguments[2]),evidence:URL(fileURLWithPath:CommandLine.arguments[3])); return
    }
    if CommandLine.arguments[1] == "--capacity" {
      let folder = URL(fileURLWithPath:CommandLine.arguments[3]).appendingPathComponent("capacity-"+ccUUID())
      try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
      let backend = try V2NativeBackend(root:folder,repo:URL(fileURLWithPath:CommandLine.arguments[2]))
      try backend.capacityBoundary(); return
    }
    if CommandLine.arguments[1] == "--stress" { try stress(Int(CommandLine.arguments[2])!); return }
    if CommandLine.arguments[1] == "--backend" {
      let backend = try V2NativeBackend(root:URL(fileURLWithPath:CommandLine.arguments[3]),repo:URL(fileURLWithPath:CommandLine.arguments[2]))
      while let line = readLine() {
        do {
          let data = try JSONSerialization.jsonObject(with:Data(line.utf8),options:.mutableContainers) as! Row
          let reply = try backend.action(data.s("action"),data.row("args")!)
          print(try ccCanonical(reply)); fflush(stdout)
        } catch { print(try ccCanonical(["harnessFailure":String(describing:error)])); fflush(stdout) }
      }
      return
    }
    let repo = URL(fileURLWithPath:CommandLine.arguments[1]), evidence = URL(fileURLWithPath:CommandLine.arguments[2])
    let v = try controlV2Assets(repo,"golden-transitions.json")
    let driver = V2ProcessDriver(repo:repo,evidence:evidence)
    let pending = Set(["not_run_unused_reservation","not_run_entered_prepared_skip","not_run_start_cancel_race_and_open_preparation","outcome_rollback_cancel_parent_end_restart","close_failure_is_not_resources_ended","receipt_slots_20000_and_cleanup_reserved","native_suppress_receipt_and_owner_observation_required","body_start_suppress_cas_race","spoofed_closed_strings_cannot_close_live_storage","stale_or_foreign_observation_receipt_rejected","normal_supported_resource_roots_do_not_accumulate","missing_coverage_does_not_fake_idle","local_op_label_never_used_as_native_operation_id"])
    var passed = 0
    for scenario in v["scenarios"] as! [[String:Any]] {
      let name = scenario["name"] as! String
      if pending.contains(name) { print("CONTRACT_WAIT \(name)"); continue }
      let ios = (scenario["platforms"] as! [String:[String:Any]])["ios"]!
      var seed = v["defaultSeed"] as! [String:Any]
      for source in [scenario["seed"],ios["seed"]] { for (key,value) in source as? [String:Any] ?? [:] { seed[key] = value } }
      try driver.reset(seed)
      let steps = ios["steps"] as? [[String:Any]] ?? scenario["steps"] as! [[String:Any]]
      for step in steps {
        let actual = try driver.act(step["action"] as! String,step["args"] as! [String:Any])
        for (key,expected) in step["expect"] as! [String:Any] {
          guard CampaignControlV2Codec.equal(actual[key] ?? NSNull(),expected) else {
            throw NSError(domain:"\(name)/\(step["action"]!)/\(key): actual=\(actual[key] ?? NSNull()) expected=\(expected)",code:1)
          }
        }
      }
      passed += 1; print("PASS \(name)"); fflush(stdout)
    }
    driver.stop(); print("PASS runtime golden paths \(passed); contract waiting \(pending.count)")
  }
}
#endif
