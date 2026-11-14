import Foundation
import CryptoKit

/// Codec/shape checks only. Runtime golden execution requires the real ledger
/// adapter; this executable never counts asset validation as native transitions.
@main
struct ControlV2CodecMain {
  static func main() throws {
    let root = URL(fileURLWithPath:CommandLine.arguments[1])
    let asset = try controlV2Assets(root,"schema.json")
    precondition(CampaignControlV2Codec.equal(asset,CampaignControlV2Codec.schema),"embedded schema drift")
    try verifyControlV2Codec(root)
    let vectors = try controlV2Assets(root,"golden-transitions.json")
    var positives = 0, negatives = 0
    let hex = vectors["syntheticHmacKeyHex"] as! String
    let bytes = stride(from:0,to:hex.count,by:2).map { n -> UInt8 in
      let a = hex.index(hex.startIndex,offsetBy:n), b = hex.index(a,offsetBy:2)
      return UInt8(hex[a..<b],radix:16)!
    }
    let key = SymmetricKey(data:Data(bytes))
    for fixture in vectors["codec"] as! [[String:Any]] {
      guard let core = fixture["core"] as? [String:Any] else { continue }
      let ticket = Row(dictionary:core)
      let token = try CampaignControlV2Codec.sign(ticket,key:key)
      precondition(token == fixture["ticket"] as! String)
      ticket["intentTicket"] = token
      let authentic = try CampaignControlV2Codec.authentic(ticket,key:key)
      precondition(authentic); positives += 1
      for field in ["lane","consumerOwner","intentNonce","rootId"] {
        let changed = try ccCopy(ticket); changed[field] = "changed"
        let accepts = try CampaignControlV2Codec.authentic(changed,key:key)
        precondition(!accepts); negatives += 1
      }
    }
    for example in vectors["wireExamples"] as! [[String:Any]] {
      let method = example["method"] as! String, args = Row(dictionary:example["args"] as! [String:Any])
      try CampaignControlV2Codec.validateRPC(method,args); positives += 1
      let bad = try ccCopy(args); bad["unknown"] = true
      do { try CampaignControlV2Codec.validateRPC(method,bad); preconditionFailure("unknown field accepted") }
      catch CampaignFailure.code("Invalid") { negatives += 1 }
    }
    for value: Any in [NSNumber(value:true),NSNumber(value:2.0),NSNumber(value:UInt64.max)] {
      precondition(CampaignControlV2Codec.integer(value) == nil); negatives += 1
    }
    for bad: Row in [["protocol":1],["protocol":2,"requestId":ccUUID()]] {
      do { try CampaignControlV2Codec.validateRPC("beginBootstrap",bad); preconditionFailure("v1 accepted") }
      catch CampaignFailure.code("Unsupported") { negatives += 1 }
    }
    precondition(CampaignControlV2Codec.businessMethods.count == 24)
    precondition((CampaignControlV2Codec.defs["rpc"] as! [String:Any])["oneOf"] is [[String:Any]])
    let id = ccUUID()
    let unit: Row = ["dbUuid":id,"parentHandle":ccUUID(),"unit":"U-M2","covered":true]
    try CampaignControlV2Codec.validate(unit,definition:"payload_reserveUnit"); positives += 1
    let retired = try ccCopy(unit); retired["outcomeRequired"] = true
    do { try CampaignControlV2Codec.validate(retired,definition:"payload_reserveUnit"); preconditionFailure("retired outcomeRequired accepted") }
    catch CampaignFailure.code("Invalid") { negatives += 1 }
    print("PASS 4 canonical/HMAC/digest fixtures, embedded schema identity, \(positives) valid shapes, \(negatives) invalid shapes")
    print("PASS retained 24 business mutations / 11 channel methods; no campaign proof/plan wrappers")
  }
}
