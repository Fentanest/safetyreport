import Foundation
var now: Int64 = 1000000
let liveClock = CommandLine.arguments.count > 2
var saved: Row?
var captured: Row?
var owner = true
var failSave = false
let root = URL(fileURLWithPath:CommandLine.arguments[1])
let store = try CampaignDurableStore(url:root)
func create() throws -> CampaignLedger {
  try CampaignLedger(saved:store.load(),elapsed:{liveClock ? ccElapsedMilliseconds() : now},wall:{liveClock ? Int64(Date().timeIntervalSince1970*1000) : now},ownerValid:{owner && store.valid()},persist:{ r in
    if failSave { throw CampaignFailure.code("Fault") }
    saved = r; try store.save(r)
  })
}
let ledger: CampaignLedger
do { ledger = try create() }
catch {
  let code: String
  if case CampaignFailure.code(let c) = error { code = c } else { code = "Fault" }
  print("{\"bootError\":\"\(code)\"}"); fflush(stdout); exit(3)
}
while let line = readLine() {
  do {
    let cmd = try JSONSerialization.jsonObject(with:Data(line.utf8),options:.mutableContainers) as! Row
    let op = cmd.s("op")
    let reply: Row
    if op == "clock" { now += cmd.n("by"); reply = ["ok":true] }
    else if op == "detach" { try ledger.detached(cmd.s("engine")); reply = ["ok":true] }
    else if op == "capture" { captured = try ledger.call("status",["protocol":1],engine:cmd.s("engine")); reply = ["ok":true] }
    else if op == "captured" { reply = captured! }
    else if op == "latchAcquire" { reply = ["acquired":try SessionOperationFence.acquire(root:root,id:cmd.s("id"))] }
    else if op == "latchRelease" { try SessionOperationFence.release(root:root,id:cmd.s("id")); reply = ["ok":true] }
    else if op == "capacity" {
      let receipts = saved!.row("operation_receipt")!
      for i in 0..<max(0,20000-receipts.count) { receipts["fixture-\(i)"] = Row(dictionary:["id":"fixture-\(i)"]) }
      reply = ["ok":true]
    }
    else if op == "fault" { failSave = true; reply = ["ok":true] }
    else if op == "ownerGone" { owner = false; reply = ["ok":true] }
    else { reply = try ledger.call(cmd.s("method"),cmd.row("args")!,engine:cmd.s("engine")) }
    print(try ccCanonical(reply)); fflush(stdout)
  } catch {
    let code: String
    if case CampaignFailure.code(let c) = error { code = c } else { code = "Fault" }
    print("{\"error\":\"\(code)\"}"); fflush(stdout)
  }
}
