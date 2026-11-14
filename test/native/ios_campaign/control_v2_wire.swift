import Foundation
#if CCV2_TESTING
/// JSON lines: {method,args}; success is the exact native reply, error is the
/// schema's {code,accepted,retryable}. EOF never supplies a completion notice.
/// This invokes the SAME engine router as the Flutter plugin, including lazy
/// store creation, session binding and finish-before-get routing.
func v2WireHost(_ folder: URL) throws {
  var store: CampaignDurableStore?, ledger: CampaignLedger?
  let channel = CampaignControlV2EngineChannel(provider:{
    if let ledger = ledger { return ledger }
    let opened = try CampaignDurableStore(url:folder); store = opened
    let created = try CampaignLedger(saved:opened.load(),elapsed:{ccElapsedMilliseconds()},ownerValid:{opened.valid()},persist:{try opened.save($0)})
    ledger = created; return created
  })
  while let line = readLine() {
    autoreleasepool {
      do {
        let parsed = try JSONSerialization.jsonObject(with:Data(line.utf8),options:.mutableContainers)
        guard let command = parsed as? Row else { try ccError("Invalid") }
        guard let input = command.row("args") else {
          if command.s("method") == "finishOwnedScope" { throw CampaignFailure.lifecycle("Invalid") }
          try ccError("Invalid")
        }
        let reply = try channel.call(command.s("method"),input)
        print(try ccCanonical(reply))
      } catch { print((try? ccCanonical(ccErrorEnvelope(error))) ?? "{\"code\":\"Fault\",\"accepted\":null,\"retryable\":false}") }
      fflush(stdout)
    }
  }
  try channel.session.detach()
  withExtendedLifetime(store) {}
}
#endif
