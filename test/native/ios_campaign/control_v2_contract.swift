import Foundation
import CryptoKit

// Compile on iMac alongside CampaignLedger.swift. This is an adapter spine,
// not a claim that the v2 state transitions have already run.
protocol ControlV2GoldenDriver {
  func reset(_ seed: [String: Any]) throws
  func act(_ action: String, _ args: [String: Any]) throws -> [String: Any]
}
func controlV2Assets(_ root: URL, _ name: String) throws -> [String: Any] {
  let data = try Data(contentsOf: root.appendingPathComponent("contracts/campaign-control-v2/" + name))
  return try JSONSerialization.jsonObject(with: data) as! [String: Any]
}
func verifyControlV2Codec(_ root: URL) throws {
  let v = try controlV2Assets(root, "golden-transitions.json")
  let keyHex = v["syntheticHmacKeyHex"] as! String
  let keyBytes = stride(from: 0, to: keyHex.count, by: 2).map { n -> UInt8 in
    let a = keyHex.index(keyHex.startIndex, offsetBy: n)
    let b = keyHex.index(a, offsetBy: 2)
    return UInt8(keyHex[a..<b], radix: 16)!
  }
  let key = SymmetricKey(data: Data(keyBytes))
  for c in v["codec"] as! [[String: Any]] {
    let raw = try CampaignControlV2Codec.canonical(c["core"] ?? c["value"]!)
    precondition(raw == c["canonical"] as! String)
    let bytes = Data(raw.utf8)
    if let expected = c["hmacSha256"] as? String {
      let mac = HMAC<SHA256>.authenticationCode(for: bytes, using: key).map { String(format: "%02x", $0) }.joined()
      precondition(mac == expected)
      let b64 = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
      precondition("ct2." + b64 + "." + mac == c["ticket"] as! String)
    }
    if let expected = c["sha256"] as? String {
      precondition(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == expected)
    }
  }
}
func runControlV2GoldenTransitions(_ root: URL, _ driver: ControlV2GoldenDriver) throws {
  let v = try controlV2Assets(root, "golden-transitions.json")
  for c in v["scenarios"] as! [[String: Any]] {
    var seed = v["defaultSeed"] as! [String: Any]
    for (k, value) in (c["seed"] as? [String: Any] ?? [:]) { seed[k] = value }
    let policy = (c["platforms"] as! [String: [String: Any]])["ios"]!
    if (policy["executor"] ?? c["executor"]) as? String != "native_only" { continue }
    for (k, value) in (policy["seed"] as? [String: Any] ?? [:]) { seed[k] = value }
    try driver.reset(seed)
    let steps = (policy["steps"] ?? c["steps"]!) as! [[String: Any]]
    precondition(!steps.isEmpty, "unsupported must be asserted, never skipped")
    for st in steps {
      let actual = try driver.act(st["action"] as! String, st["args"] as! [String: Any])
      for (key, expected) in st["expect"] as! [String: Any] {
        precondition(NSDictionary(dictionary: [key: actual[key] ?? NSNull()]).isEqual(to: [key: expected]), "\(c["name"]!)/\(key)")
      }
    }
  }
}
